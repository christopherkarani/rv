import ArgumentParser
import RVDomain
import RVTheme
import Foundation

/// Q1's new names (`rv why`, `rv unlock`, `rv guard <host>`, `rv watch
/// <host>`, `rv secrets add`) run the command they name before help, the
/// typo check or the parser sees the arguments, so each prints the same
/// bytes and exits with the same code as its old spelling, except that a
/// parse error or usage line names the command in the words typed
/// (`inTypedWords`). The table is `CommandVocabulary.Alias`.
public enum CommandAlias {
    /// `arguments` with a leading alias rewritten, also after `rv help`.
    /// An alias missing its host is left as typed: `refusal` answers it.
    public static func expanded(_ arguments: [String]) -> [String] {
        let help = CommandVocabulary.Command.help.rawValue
        if arguments.first == help {
            let rest = Array(arguments.dropFirst())
            if let alias = CommandVocabulary.Alias.leading(rest), alias.runs.contains(CommandVocabulary.Alias.hostSlot) {
                // `rv help guard`: the page of what it runs, `rv host mode`.
                let page = alias.runs.prefix { $0 != CommandVocabulary.Alias.hostSlot }
                return [help] + page + rest.dropFirst(alias.words.count)
            }
            return [help] + expanded(rest)
        }
        switch CommandVocabulary.expand(arguments) {
        case .unchanged, .missingArgument: return arguments
        case .expanded(let rewritten): return rewritten
        }
    }

    /// `rv guard` alone: name the agent, the way `rv host` lists them.
    static func refusal(_ arguments: [String]) -> String? {
        guard case .missingArgument(let alias) = CommandVocabulary.expand(arguments) else { return nil }
        let program = CommandVocabulary.program
        let typed = ([program] + alias.words).joined(separator: " ")
        return "\(program): \(typed) needs an agent, as in \(typed) claude. \(CommandVocabulary.Command.host.invocation) lists them.\n"
    }

    /// The words an alias starts with, for the typo check: `why`, `unlock`,
    /// `guard`, `watch` (`secrets add` starts with a command).
    static var leadingWords: [String] {
        CommandVocabulary.Alias.allCases.compactMap(\.words.first)
    }

    /// What `RV.main` would print for an alias spelling that fails to
    /// parse (a missing argument, a refused flag, a help request the
    /// parser answers), in the words typed; nil when it parses or no alias
    /// ran. Printed and exited with the parser's own code.
    public static func parseRefusal(
        typed given: [String], expanded: [String], environment: [String: String] = [:], stderrIsTTY: Bool = false
    ) -> (text: String, code: Int32)? {
        guard given != expanded else { return nil }
        let typed = CommandVocabulary.appFirst(given)
        // rv ink: `rv auth login` with no app asks which, with the ways out.
        if typed.count == 2, typed[0] == "auth", ["login", "logout"].contains(typed[1]) {
            let verb = typed[1]
            let question = verb == "login" ? "Sign in to which app?" : "Sign out of which app?"
            let apps = ["github", "vercel", "codex", "agy"].map { "rv auth \($0) \(verb)" }
            return (Ink(colorOffPalette).error(question, commands: apps).dropLast().description, 64)
        }
        do {
            _ = try RV.parseAsRoot(expanded)
            return nil
        } catch {
            let code = RV.exitCode(for: error).rawValue
            // A help page the parser answers prints as it is; a mistake ends
            // in rv ink, as the old spelling's does (`CLIErrorRender`).
            guard code != 0 else { return (inTypedWords(RV.fullMessage(for: error), typed: typed), code) }
            let palette = BoxInk.palette(isTerminal: stderrIsTTY, environment: environment)
            var text = CLIErrorRender.message(for: error, arguments: expanded, palette: palette) ?? ""
            if text.hasSuffix("\n") { text.removeLast() }
            // `rv guard nope` points to `rv guard --help`, the name typed,
            // not the `rv host mode --help` it runs.
            if let alias = CommandVocabulary.Alias.leading(typed),
                alias.runs.contains(CommandVocabulary.Alias.hostSlot)
            {
                text = text.replacingOccurrences(
                    of: CLIErrorRender.helpCommand(expanded), with: alias.invocation + " --help")
            }
            return (inTypedWords(text, typed: typed), code)
        }
    }

    /// ArgumentParser names the command an alias runs, so a parse error
    /// or usage line under `rv auth login` would say `rv login connect`.
    /// This puts the words the person typed back: each `rv <runs>` that
    /// ends at a word boundary becomes the alias's invocation. Aliases that
    /// take a host (`rv guard claude`) keep the parser's words.
    public static func inTypedWords(_ text: String, typed given: [String]) -> String {
        let arguments = CommandVocabulary.appFirst(given)
        guard let alias = CommandVocabulary.Alias.leading(arguments),
            alias.runs.contains(CommandVocabulary.Alias.hostSlot) == false
        else { return text }
        let target = alias.target
        let invocation = alias.invocation
        var result = ""
        var rest = text[...]
        while let range = rest.range(of: target) {
            let next = rest[range.upperBound...].first
            let endsAWord = next.map { $0.isLetter == false && $0.isNumber == false && $0 != "-" && $0 != "_" } ?? true
            result += rest[..<range.lowerBound]
            result += endsAWord ? invocation : target
            rest = rest[range.upperBound...]
        }
        guard alias == .authLogin || alias == .authLogout else { return result + rest }
        // A usage line shows the app first, as help does: `rv auth <provider> login`.
        let verb = alias == .authLogin ? "login" : "logout"
        return (result + rest).replacingOccurrences(
            of: "rv auth \(verb) <provider>", with: "rv auth <provider> \(verb)")
    }
}
