import ArgumentParser
import Foundation
import RVDomain
import RVTheme
import Testing
@testable import RVCLI

/// One error style for every command (N18), the right command in the
/// help line (B14: never "Usage: rv <subcommand>"), and `rv help WORD`
/// for a word that is no command (N16).
@Suite("CLI errors read as rv ink")
struct CLIErrorRenderTests {
    static func parseError(_ arguments: [String]) -> Error? {
        do {
            _ = try RV.parseAsRoot(arguments)
            return nil
        } catch {
            return error
        }
    }

    @Test("an unknown option names the command's own help")
    func unknownOption() throws {
        let error = try #require(Self.parseError(["status", "--json"]))
        let text = try #require(CLIErrorRender.message(for: error, arguments: ["status", "--json"], palette: colorOffPalette))
        #expect(text.hasPrefix("✕ Unknown option '--json'."))
        #expect(text.contains("rv status --help"))
        #expect(text.contains("Usage:") == false)
        #expect(text.contains("Error:") == false)
    }

    @Test("a missing argument names the deepest command typed")
    func missingArgument() throws {
        let arguments = ["keys", "forget"]
        let error = try #require(Self.parseError(arguments))
        let text = try #require(CLIErrorRender.message(for: error, arguments: arguments, palette: colorOffPalette))
        #expect(text.hasPrefix("✕ "))
        #expect(text.contains("rv keys forget --help"))
    }

    @Test("a command's own usage mistake shows an example, not the root usage")
    func usageError() throws {
        let text = try #require(CLIErrorRender.message(
            for: CLIUsageError("rv why needs the command to judge, in quotes", examples: ["rv why 'git reset --hard'"]),
            arguments: ["why"], palette: colorOffPalette))
        #expect(text == "✕ rv why needs the command to judge, in quotes.\n\n  For example:\n    rv why 'git reset --hard'\n")
        #expect(text.contains("<subcommand>") == false)
    }

    @Test("an exit code a command chose prints nothing more")
    func chosenExitCode() {
        #expect(CLIErrorRender.message(for: ExitCode(2), arguments: ["undo"], palette: colorOffPalette) == nil)
    }

    @Test("help for a command path stops at the first word that is no command")
    func helpCommand() {
        #expect(CLIErrorRender.helpCommand(["keys", "forget", "X"]) == "rv keys forget --help")
        #expect(CLIErrorRender.helpCommand(["log", "--bogus"]) == "rv log --help")
        #expect(CLIErrorRender.helpCommand(["--bogus"]) == "rv --help")
    }

    @Test("rv help WORD refuses a word that is no command, and only that")
    func unknownHelpTopic() {
        func refusal(_ arguments: [String]) -> String? {
            HelpDispatch.unknownTopic(arguments: arguments, environment: [:], stderrIsTTY: false)
        }
        #expect(refusal(["help", "nosuchthing"])?.contains("No command \"nosuchthing\"") == true)
        #expect(refusal(["help", "keys"]) == nil)
        #expect(refusal(["help", "all"]) == nil)
        #expect(refusal(["help", "help"]) == nil)
        #expect(refusal(["help", "undo a delete"]) == nil)
        #expect(refusal(["help", "--all"]) == nil)
        #expect(refusal(["keys"]) == nil)
    }
}

@Suite("Bare rv names what a stop would have done")
struct StatusHarmTests {
    @Test("a stop reads as its harm, not its rule id (N15)")
    func harmWords() throws {
        #expect(StatusRun.statusHarm(RuleID(pack: .coreGit, pattern: "reset-hard"))?.contains(":") == false)
        #expect(StatusRun.statusHarm(RuleID(pack: .coreGit, pattern: "reset-hard")) != nil)
        let selfProtection = try #require(RuleID(rawValue: "rv.indeterminate:selfProtection"))
        let unresolved = try #require(RuleID(rawValue: "rv.indeterminate:unresolvedInvocation"))
        #expect(StatusRun.statusHarm(selfProtection) == "touches rv's own files")
        #expect(StatusRun.statusHarm(unresolved) == "runs something rv can't read")
    }
}
