/// C1 shell-pipeline vocabulary: a single command's typed command line.
///
/// `Argv` replaces ad-hoc `[String]` threading between pipeline stages.
/// `program` is argv0 and `args` the ordered operands.
///
/// This is the parsed form of one command. `RVDomain.ShellCommand` carries
/// the raw, unparsed command string; tokenizing and segmenting it yields
/// one `Argv` per command.
public struct Argv: Sendable, Hashable {
    /// The invoked program (argv0), e.g. `"rm"`.
    public var program: String
    /// Ordered arguments following the program.
    public var args: [String]

    /// Creates an argv.
    public init(program: String, args: [String] = []) {
        self.program = program
        self.args = args
    }

    /// Builds an `Argv` from the first segment's tokens: words are consumed
    /// up to (not including) the first structural newline, so multi-segment
    /// input never merges into one command. The first word becomes `program`
    /// and the rest `args`. Returns `nil` when no
    /// words precede the first newline.
    public init?(tokens: [ShellPipeline.Token]) {
        var words: [String] = []
        words.reserveCapacity(tokens.count)
        for token in tokens {
            if token.isNewline { break }
            words.append(token.lexeme)
        }
        guard let head = words.first else { return nil }
        self.program = head
        self.args = Array(words.dropFirst())
    }

    /// Full command line in argv order: `[program] + args`.
    public var fullCommand: [String] {
        [program] + args
    }
}
