import RVDomain

/// The card for a command that prints a secret file it doesn't name. What
/// it needs is nearly always the rest, so the card says how to leave that
/// file out.
///
///     ✕ rv stopped this · prints the secrets in .env
///       grep -rn KEY .
///       Safer  grep --exclude='.env*' -rn KEY .  (the same, without .env)
extension StopFacts {
    static func leavingOut(_ read: UnnamedSecretRead, of preview: String?) -> StopFacts {
        StopFacts(
            harm: "prints the secrets in \(read.file)",
            saferCommand: preview.flatMap { without(read.name, $0) },
            saferNote: "the same, without \(read.name)",
            dontRetry: "Run it without \(read.name), or name the files you need.",
            pinnedPersonLine: meantItLine,
            pinnedAgentLine: "only OWNER can run it as it is, in their own terminal.")
    }

    /// `command` with `name` left out of each `grep`, `rg` and `find` in it.
    /// Nil when it has none, or rv does not hold all of its text. Whether
    /// that is enough is for the hook to check (`StopVoice.vetted`).
    private static func without(_ name: String, _ command: String) -> String? {
        let isPlain = name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        guard isPlain, command.contains("…") == false, command.contains(CommandLineRedaction.placeholder) == false else { return nil }
        let glob = name.hasPrefix(".env") ? ".env*" : name
        let parsed = ShellSyntax.parse(command)
        guard parsed.unresolved.isEmpty else { return nil }
        let additions = parsed.script.lists.flatMap(\.pipelines).flatMap(\.commands).compactMap { part -> (at: Int, text: String)? in
            guard case .simple(let simple) = part, let head = simple.words.first else { return nil }
            switch head.staticText {
            case "grep", "egrep", "fgrep", "ggrep":
                return (head.span.utf8.upperBound, " --exclude='\(glob)'")
            case "rg":
                return (head.span.utf8.upperBound, " -g '!\(glob)'")
            case "find":
                let folders = simple.words.dropFirst().prefix { word in
                    word.staticText.map { $0.hasPrefix("-") || $0 == "(" || $0 == "!" } == false
                }
                return folders.last.map { ($0.span.utf8.upperBound, " ! -name '\(glob)'") }
            default:
                return nil
            }
        }
        guard additions.isEmpty == false else { return nil }
        var text = Array(command.utf8)
        for addition in additions.reversed() { text.insert(contentsOf: addition.text.utf8, at: addition.at) }
        return String(decoding: text, as: UTF8.self)
    }
}
