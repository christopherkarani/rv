import Testing
import RVDomain

/// The vocabulary table's own facts. Its agreement with the parser, help
/// and docs is proven in `RVCLITests` (`CommandVocabularyParityTests`).
@Suite("Command vocabulary")
struct CommandVocabularyTests {
    @Test func invocationIsProgramThenSpelling() {
        #expect(CommandVocabulary.Command.allowOnce.invocation == "rv allow-once")
        #expect(CommandVocabulary.Command.initialize.invocation == "rv init")
        #expect(CommandVocabulary.Command.operator.invocation == "rv operator")
    }

    @Test func spellingsAreUniqueLowercaseWords() {
        let spellings = CommandVocabulary.Command.allCases.map(\.rawValue)
        #expect(Set(spellings).count == spellings.count)
        for spelling in spellings {
            #expect(spelling == spelling.lowercased() && spelling.contains(" ") == false, "\(spelling)")
        }
    }

    @Test func sixGlyphsWithTheirWords() {
        let pairs = CommandVocabulary.Glyph.allCases.map { "\($0.rawValue) \($0.word)" }
        #expect(pairs == ["◆ rv", "✕ Stopped", "◐ Watched", "✓ Done", "> Next", "⏺ Asks"])
        let events = CommandVocabulary.Glyph.allCases.compactMap { glyph in glyph.eventWord.map { "\(glyph.rawValue) \($0)" } }
        #expect(events == ["✕ stopped", "◐ would stop", "✓ ran", "⏺ asks"])
    }

    @Test func verdictWords() {
        typealias Verdict = CommandVocabulary.Verdict
        #expect([Verdict.allow, Verdict.deny, Verdict.ask, Verdict.incomplete] == ["allow", "deny", "ask", "incomplete"])
        #expect([Verdict.allowed, Verdict.blocked] == ["allowed", "blocked"])
    }

    /// Chris chose `rv protect <tool>` (2026-11-22); G6 shipped it, so it
    /// is a command and no longer a planned name.
    @Test func protectShipped() {
        #expect(CommandVocabulary.Command.protect.invocation == "rv protect")
        #expect(CommandVocabulary.plannedNames.contains { $0.spelling.hasPrefix("rv protect") } == false)
    }

    @Test func plannedTopLevelWordsAreNotCommandsYet() {
        let commands = Set(CommandVocabulary.Command.allCases.map(\.rawValue))
        let words = CommandVocabulary.plannedNames.map { $0.spelling.split(separator: " ").map(String.init) }
        #expect(words.allSatisfy { $0.first == CommandVocabulary.program })
        let newWords = Set(words.map { $0[1] }).subtracting(commands)
        #expect(newWords == ["rules"])
        let spellings = CommandVocabulary.plannedNames.map(\.spelling)
        #expect(Set(spellings).count == spellings.count)
    }

    @Test func plannedNamesReplaceCommandsRvHasToday() {
        for planned in CommandVocabulary.plannedNames {
            guard let today = planned.today else { continue }
            let word = today.split(separator: " ").dropFirst().first.map(String.init)
            #expect(word.flatMap(CommandVocabulary.Command.init(rawValue:)) != nil, "\(today)")
        }
    }

    @Test func aliasesNameTheirOldSpellings() {
        let pairs = CommandVocabulary.Alias.allCases.map { "\($0.spelling) = \($0.target)" }
        #expect(pairs == [
            "rv why = rv explain",
            "rv unlock = rv allow-once",
            "rv guard <host> = rv host mode <host> block",
            "rv watch <host> = rv host mode <host> observe",
            "rv secrets add = rv secrets set",
            "rv audit forward status = rv connect status",
            "rv keys add = rv keep",
            "rv log --week = rv week",
            "rv log week = rv week",
            "rv auth login = rv login connect",
            "rv auth logout = rv login logout",
            "rv auth status = rv login check",
            "rv auth = rv login",
            "rv agents = rv hooks",
        ])
    }

    @Test func aliasesRunCommandsRvHas() {
        for alias in CommandVocabulary.Alias.allCases {
            #expect(alias.runs.first.flatMap(CommandVocabulary.Command.init(rawValue:)) != nil, "\(alias)")
            let first = alias.words[0]
            // A new top-level word is not a command; `secrets add` is under
            // one, and `auth login` under the new word `auth`.
            let underAWord = CommandVocabulary.Command(rawValue: first) != nil
                || CommandVocabulary.Alias(rawValue: first) != nil
            #expect(alias.words.count == 1 ? CommandVocabulary.Command(rawValue: first) == nil : underAWord, "\(alias)")
        }
    }

    @Test func expandFillsTheHostSlot() {
        #expect(CommandVocabulary.expand(["guard", "claude"]) == .expanded(["host", "mode", "claude", "block"]))
        #expect(CommandVocabulary.expand(["watch", "--json", "cursor"]) == .expanded(["host", "mode", "--json", "cursor", "observe"]))
        #expect(CommandVocabulary.expand(["guard"]) == .missingArgument(.guard))
        #expect(CommandVocabulary.expand(["guard", "-h"]) == .expanded(["host", "mode", "-h"]))
        #expect(CommandVocabulary.expand(["why"]) == .expanded(["explain"]))
        #expect(CommandVocabulary.expand(["secrets", "add", "K"]) == .expanded(["secrets", "set", "K"]))
        #expect(CommandVocabulary.expand(["secrets", "list"]) == .unchanged)
        // The five-word cut: `rv keys add` and `rv log --week`.
        #expect(CommandVocabulary.expand(["keys", "add"]) == .expanded(["keep"]))
        #expect(CommandVocabulary.expand(["keys", "add", "STRIPE_KEY"]) == .expanded(["keep", "STRIPE_KEY"]))
        #expect(CommandVocabulary.expand(["keys", "forget", "K"]) == .unchanged)
        #expect(CommandVocabulary.expand(["log", "--week", "--json"]) == .expanded(["week", "--json"]))
        #expect(CommandVocabulary.expand(["log", "--all"]) == .unchanged)
        #expect(CommandVocabulary.expand(["explain", "why"]) == .unchanged)
        #expect(CommandVocabulary.expand([]) == .unchanged)
    }

    /// `rv auth codex login` is the spelling rv shows (Chris, 2026-12-20);
    /// `rv auth login codex` still runs the same command.
    @Test func authTakesTheAppFirst() {
        #expect(CommandVocabulary.expand(["auth", "codex", "login"]) == .expanded(["login", "connect", "codex"]))
        #expect(CommandVocabulary.expand(["auth", "codex", "login"]) == CommandVocabulary.expand(["auth", "login", "codex"]))
        #expect(CommandVocabulary.expand(["auth", "claude", "logout"]) == .expanded(["login", "logout", "claude"]))
        #expect(CommandVocabulary.expand(["auth", "github", "status"]) == .expanded(["login", "check", "github"]))
        #expect(CommandVocabulary.expand(["auth", "codex", "login", "--device-code"])
            == .expanded(["login", "connect", "codex", "--device-code"]))
        // A flag or another verb in the app's place stays where it was typed.
        #expect(CommandVocabulary.appFirst(["auth", "--json", "login"]) == ["auth", "--json", "login"])
        #expect(CommandVocabulary.appFirst(["auth", "login", "logout"]) == ["auth", "login", "logout"])
        #expect(CommandVocabulary.appFirst(["auth", "list", "status"]) == ["auth", "list", "status"])
        #expect(CommandVocabulary.appFirst(["auth", "codex"]) == ["auth", "codex"])
    }

    /// `rv codex auth login` signs in, as `rv auth codex login` does,
    /// instead of starting a box that runs `codex auth login` inside it.
    @Test func agentFirstAuthIsTheSameSignIn() {
        #expect(CommandVocabulary.expand(["codex", "auth", "login"]) == CommandVocabulary.expand(["auth", "codex", "login"]))
        #expect(CommandVocabulary.expand(["agy", "auth", "logout"]) == .expanded(["login", "logout", "agy"]))
        #expect(CommandVocabulary.expand(["claude", "auth", "status"]) == .expanded(["login", "check", "claude"]))
        #expect(CommandVocabulary.expand(["codex", "auth", "login", "--device-code"])
            == .expanded(["login", "connect", "codex", "--device-code"]))
        // Anything else after the agent still goes to the agent in its box.
        #expect(CommandVocabulary.expand(["codex", "exec", "auth", "login"]) == .unchanged)
        #expect(CommandVocabulary.expand(["codex", "login"]) == .expanded(["login", "connect", "codex"]))
        #expect(CommandVocabulary.expand(["codex", "fix the login page"]) == .unchanged)
        #expect(CommandVocabulary.expand(["pi", "auth", "login"]) == .unchanged)
    }
}
