/// rv's own flags typed after a quoted command: `rv why 'git push --force' --json`.
///
/// `rv why` and `rv test` take the rest of the line as the command, so
/// `rv why git push --force` judges `git push --force`. When the first word
/// is a whole quoted command (it holds a space), every word after it that
/// starts with `-` is rv's own flag instead: a known one applies, and an
/// unknown one is a usage error (exit 64), never more command text.
/// Unquoted words stay the command, flags and all.
struct TrailingFlags: Equatable {
    var command: [String]
    var json = false
    var robot = false
    var plain = false
    var noColor = false
    /// `--all` (rv why) or `--explain` (rv test), when `extra` allows it.
    var extra = false

    static func split(_ parts: [String], verb: String, extra extraFlag: String?) throws -> TrailingFlags {
        guard parts.count >= 2, let first = parts.first, first.contains(where: \.isWhitespace),
            parts.dropFirst().allSatisfy({ $0.hasPrefix("-") })
        else { return TrailingFlags(command: parts) }
        var flags = TrailingFlags(command: [first])
        for flag in parts.dropFirst() {
            switch flag {
            case "--json": flags.json = true
            case "--robot": flags.robot = true
            case "--plain": flags.plain = true
            case "--no-color": flags.noColor = true
            case _ where flag == extraFlag: flags.extra = true
            default:
                throw CLIUsageError(
                    "rv \(verb) has no \(flag) option. Put rv's own options outside the quotes",
                    examples: ["rv \(verb) '\(first)' --json"])
            }
        }
        return flags
    }

    func applied(to format: FormatFlags) -> FormatFlags {
        var format = format
        format.json = format.json || json
        format.robot = format.robot || robot
        format.plain = format.plain || plain
        format.noColor = format.noColor || noColor
        return format
    }
}
