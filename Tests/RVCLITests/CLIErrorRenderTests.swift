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
        // `rv status --json` is real since the one look; `--bogus` is not.
        let error = try #require(Self.parseError(["status", "--bogus"]))
        let text = try #require(CLIErrorRender.message(for: error, arguments: ["status", "--bogus"], palette: colorOffPalette))
        #expect(text.hasPrefix("✕ Unknown option '--bogus'."))
        #expect(text.contains("rv status --help"))
        #expect(text.contains("Usage:") == false)
        #expect(text.contains("Error:") == false)
    }

    @Test("a missing argument names the deepest command typed")
    func missingArgument() throws {
        // `rv keys forget` opens a picker since the one look, so its name is optional.
        let arguments = ["secrets", "remove"]
        let error = try #require(Self.parseError(arguments))
        let text = try #require(CLIErrorRender.message(for: error, arguments: arguments, palette: colorOffPalette))
        #expect(text.hasPrefix("✕ "))
        #expect(text.contains("rv secrets remove --help"))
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

    /// A refused close says where the work is kept on the lines after the
    /// first. They were dropped from 20 to 25 December 2026.
    @Test("a refusal of more than one line keeps them all, as written")
    func laterLines() throws {
        let refusal = ValidationError("workspace close refused: src/a changed\nthe work is kept in /b/kept-1\nremove: rm -r /b/kept-1")
        let text = try #require(CLIErrorRender.message(for: refusal, arguments: ["workspace", "close"], palette: colorOffPalette))
        #expect(text == """
            ✕ Workspace close refused: src/a changed.

              the work is kept in /b/kept-1
              remove: rm -r /b/kept-1

              How to use it:
                rv workspace close --help

            """)
        let line = try #require(CLIErrorRender.agentJSON(for: refusal, arguments: ["workspace", "close"], code: 64))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["message"] as? String == "Workspace close refused: src/a changed.")
        #expect(object["why"] as? [String] == ["the work is kept in /b/kept-1", "remove: rm -r /b/kept-1"])
        #expect(line.filter { $0 == "\n" }.count == 1)
    }

    @Test("help for a command path stops at the first word that is no command")
    func helpCommand() {
        #expect(CLIErrorRender.helpCommand(["keys", "forget", "X"]) == "rv keys forget --help")
        #expect(CLIErrorRender.helpCommand(["log", "--bogus"]) == "rv log --help")
        #expect(CLIErrorRender.helpCommand(["--bogus"]) == "rv --help")
    }

    /// Under agent markers with stderr off a terminal every error is one
    /// JSON line (the one look's agent contract, 2026-12-20).
    @Test("an agent gets a usage mistake as one JSON line with an example")
    func agentJSONUsage() throws {
        let line = try #require(CLIErrorRender.agentJSON(
            for: CLIUsageError("rv why needs the command to judge, in quotes", examples: ["rv why 'git reset --hard'"]),
            arguments: ["why"], code: ExitStatus.usage.rawValue))
        #expect(line == #"{"status":"error","reason":"usage","message":"rv why needs the command to judge, in quotes.","next":{"command":"rv why 'git reset --hard'","needs_you":false},"exit":64}"# + "\n")
        #expect(line.filter { $0 == "\n" }.count == 1)
    }

    @Test("an agent gets a parse error as one JSON line naming the command's help")
    func agentJSONParseError() throws {
        let error = try #require(Self.parseError(["status", "--bogus"]))
        let code = RV.exitCode(for: error).rawValue
        let line = try #require(CLIErrorRender.agentJSON(for: error, arguments: ["status", "--bogus"], code: code))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["status"] as? String == "error")
        #expect(object["reason"] as? String == "usage")
        #expect(object["exit"] as? Int == Int(ExitStatus.usage.rawValue))
        #expect((object["message"] as? String)?.hasPrefix("Unknown option '--bogus'.") == true)
        let next = try #require(object["next"] as? [String: Any])
        #expect(next["command"] as? String == "rv status --help")
        #expect(next["needs_you"] as? Bool == false)
        #expect(line.hasSuffix("}\n"))
    }

    private struct Broke: Error, CustomStringConvertible {
        var description: String { "the \"store\" broke\nsecond line" }
    }

    @Test("an agent gets any other error as one JSON line, reason failed, escaped")
    func agentJSONGenericError() throws {
        let line = try #require(CLIErrorRender.agentJSON(for: Broke(), arguments: ["log"], code: 1))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        #expect(object["reason"] as? String == "failed")
        #expect(object["exit"] as? Int == 1)
        #expect(object["message"] as? String == "The \"store\" broke.")
        #expect((object["next"] as? [String: Any])?["command"] as? String == "rv log --help")
        #expect(line.filter { $0 == "\n" }.count == 1)
    }

    @Test("an exit code a command chose gives an agent no second line")
    func agentJSONChosenExitCode() {
        #expect(CLIErrorRender.agentJSON(for: ExitCode(2), arguments: ["undo"], code: 2) == nil)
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
