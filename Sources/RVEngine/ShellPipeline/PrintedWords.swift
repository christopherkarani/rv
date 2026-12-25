import Foundation
import RVDomain

/// A word whose substitution prints text rv can read (`` git branch `printf
/// %s -D` feature ``), written as that text. Rules that read a command's
/// options never see one a substitution prints, and an option they don't
/// know is no reason to stop (`git branch $(date +%F)`).
///
/// Only a lone `echo` or `printf` of static words counts. Any other
/// substitution stays as written.
enum PrintedWords {
    /// `word` with what its substitutions print in place, quoted; nil when
    /// it has none rv can read, or when `source` alone is not this word.
    static func spelling(of word: ShellSyntax.Word, source: String) -> String? {
        guard let words = printed(word) else { return nil }
        // A span inside a backtick body is clamped, not exact.
        let alone = ShellSyntax.parse(source)
        guard alone.ambiguous == false, alone.script.topLevelCommands.count == 1,
              case .simple(let only) = alone.script.topLevelCommands[0], only.words.count == 1, only.redirects.isEmpty,
              only.assignments.isEmpty, printed(only.words[0]) == words
        else { return nil }
        return words.map(ShellPipeline.plainlyQuoted).joined(separator: " ")
    }

    private static func printed(_ word: ShellSyntax.Word) -> [String]? {
        // Alone and unquoted, the shell splits the text into words.
        if word.parts.count == 1, case .commandSubstitution(let script, _) = word.parts[0] {
            guard let text = output(of: script) else { return nil }
            let words = text.split(whereSeparator: { " \t\n".contains($0) }).map(String.init)
            return words.isEmpty ? nil : words
        }
        var found = false
        func resolved(_ parts: [ShellSyntax.WordPart], quoted: Bool) -> [ShellSyntax.WordPart]? {
            var out: [ShellSyntax.WordPart] = []
            for part in parts {
                switch part {
                case .commandSubstitution(let script, _):
                    guard let text = output(of: script), quoted || text.contains(where: \.isWhitespace) == false
                    else { return nil }
                    found = true
                    out.append(.singleQuoted(text))
                case .doubleQuoted(let inner):
                    guard let inner = resolved(inner, quoted: true) else { return nil }
                    out += inner
                default:
                    out.append(part)
                }
            }
            return out
        }
        guard let parts = resolved(word.parts, quoted: false), found,
              let text = ShellSyntax.Word(parts: parts, span: word.span).staticText
        else { return nil }
        return [text]
    }

    /// What a body that is one `echo` or `printf` of static words prints,
    /// its last line breaks dropped as the shell drops them.
    private static func output(of script: ShellSyntax.Script) -> String? {
        guard script.lists.count == 1, let list = script.lists.first, list.background == false,
              list.pipelines.count == 1, let pipeline = list.pipelines.first, pipeline.commands.count == 1,
              case .simple(let simple) = pipeline.commands[0], simple.redirects.isEmpty, simple.assignments.isEmpty
        else { return nil }
        let words = simple.words.compactMap(\.staticText)
        guard words.count == simple.words.count, let name = words.first else { return nil }
        var text: String
        switch name {
        case "echo":
            let shown = words.dropFirst().drop { $0 == "-n" }
            if let option = shown.first, option.count > 1, option.hasPrefix("-"),
               option.dropFirst().allSatisfy({ "neE".contains($0) }) { return nil }
            text = shown.joined(separator: " ")
            if text.contains("\\") { return nil }
        case "printf":
            var arguments = words.dropFirst()
            if arguments.first == "--" { arguments = arguments.dropFirst() } else if arguments.first?.hasPrefix("-") == true { return nil }
            guard let written = arguments.popFirst() else { return nil }
            let format = written.replacingOccurrences(of: "\\n", with: "\n")
            let pieces = format.components(separatedBy: "%s")
            guard pieces.count <= 2, pieces.allSatisfy({ $0.contains("%") == false && $0.contains("\\") == false })
            else { return nil }
            text = pieces.count == 1 ? format : arguments.map { pieces[0] + $0 + pieces[1] }.joined()
        default:
            return nil
        }
        while text.last == "\n" { text.removeLast() }
        // A quote in it is the plain-quote pass's to spell.
        return text.isEmpty || text.contains(where: { "'\"".contains($0) }) ? nil : text
    }
}
