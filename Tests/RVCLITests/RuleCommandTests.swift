import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVIPC
import RVPolicy
@testable import RVCLI

/// F4 `rv rule "…"`: compile, test on examples, save a stricter rule with
/// no owner check; `rv rule undo` is the owner's.
@Suite("rv rule")
struct RuleCommandTests {
    struct Fixed: EnglishCompiler {
        let result: EnglishCompileResult
        func compile(_ english: String) async throws -> EnglishCompileResult { result }
    }

    static func preview(_ verdict: TypedRuleVerdict, _ predicate: PolicyPredicate, allowedToSave: Bool = true) -> Fixed {
        Fixed(result: .preview(TypedRulePreview(
            sentence: "s",
            rule: PolicyDocumentRule(id: RuleID(pack: .typedGit, pattern: "t-\(verdict.rawValue)"), verdict: verdict, predicate: predicate),
            allowedToSave: allowedToSave)))
    }

    static func machineRules(_ home: HomeDirectory) throws -> [PolicyDocumentRule] {
        try PolicyWorkspace(home: home).loadMachineDocument().rules
    }

    static func add(
        _ home: HomeDirectory, _ args: [String], compiler: any EnglishCompiler = FakeEnglishCompiler(),
        terminal: Bool = false
    ) async throws -> (stdout: String, stderr: String, exit: Int32) {
        let out = CLIOutputCapture()
        var exit: Int32 = 0
        try await withCLIProcess(
            home: home, stdinIsTTY: terminal, stdoutIsTTY: terminal, workspacePath: home.rawValue,
            englishCompiler: compiler, output: out
        ) {
            do {
                var command = try RuleAdd.parse(args)
                try await command.run()
            } catch let code as ExitCode {
                exit = code.rawValue
            }
        }
        return (out.stdout, out.stderr, exit)
    }

    @Test func aStricterRuleIsTestedAndSavedWithNoOwnerCheck() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(home, ["never force-push main"])
        #expect(result.exit == 0)
        #expect(result.stderr.isEmpty)
        #expect(result.stdout == """

              Understood: stop git push --force → main

              Tested on 4 commands
                ✕ git push --force origin main
                ✕ git push -f origin HEAD:main
                ✓ git push --force origin feature/login
                ✓ git push origin main

              ✓ Saved. Stricter rules apply right away.  undo: rv rule undo

            """)
        #expect(try Self.machineRules(home).map(\.predicate) == [.gitPush(force: .exactly(.force), branch: "main")])
    }

    @Test func theDefaultSubcommandTakesTheSentence() throws {
        let parsed = try RuleCommand.parseAsRoot(["never force-push main"])
        #expect((parsed as? RuleAdd)?.sentence == "never force-push main")
        #expect(try RuleCommand.parseAsRoot(["undo"]) is RuleUndo)
    }

    @Test func anAskRuleShowsTheAskGlyph() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(home, ["x"], compiler: Self.preview(.ask, .gitReset(mode: .hard)))
        #expect(result.exit == 0)
        #expect(result.stdout.contains("  Understood: ask git reset --hard\n"))
        #expect(result.stdout.contains("    ⏺ git reset --hard\n"))
        #expect(result.stdout.contains("    ✓ git status\n"))
    }

    @Test func dryRunSavesNothing() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(home, ["never force-push main", "--dry-run"])
        #expect(result.exit == 0)
        #expect(result.stdout.hasSuffix("\n  Not saved (--dry-run).\n"))
        #expect(try Self.machineRules(home).isEmpty)
    }

    @Test func anAllowIsTheOwnersAndNothingChanges() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(home, ["let me reset"], compiler: Self.preview(.allow, .gitReset(mode: .hard)))
        #expect(result.exit == OwnerConfirmation.refusalExitCode)
        #expect(result.stderr == "rv rule: an allow rule is looser, so the owner saves it at a terminal: "
            + "rv policy draft \"let me reset\" --save. Nothing changed.\n")
        #expect(try Self.machineRules(home).isEmpty)
    }

    @Test func aSentenceRvCannotReadSavesNothing() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(home, ["npm publish"])
        #expect(result.exit == 1)
        #expect(result.stderr.hasPrefix("rv rule: "))
        #expect(result.stderr.hasSuffix(". Nothing changed.\n"))
        #expect(try Self.machineRules(home).isEmpty)
    }

    @Test func aStricterRuleAlreadySavedIsAlreadyOn() async throws {
        let home = try isolatedHome()
        _ = try await Self.add(home, ["never force-push main"])
        let again = try await Self.add(home, ["x"], compiler: Self.preview(.ask, .gitPush(force: .exactly(.force), branch: "main")))
        #expect(again.exit == 0)
        #expect(again.stdout.hasSuffix("  ✓ Already on: a rule at least this strict is saved. Nothing to save.\n"))
        #expect(try Self.machineRules(home).map(\.verdict) == [.deny])
    }

    // MARK: undo

    static func undo(_ home: HomeDirectory, terminal: Bool, owner: UIAuthenticationOutcome? = nil) async throws
        -> (stdout: String, stderr: String, exit: Int32)
    {
        let out = CLIOutputCapture()
        var exit: Int32 = 0
        try await withCLIProcess(
            home: home, stdinIsTTY: terminal, stdoutIsTTY: terminal, workspacePath: home.rawValue,
            ownerAuthOutcome: owner, output: out
        ) {
            do {
                var command = try RuleUndo.parse([])
                try await command.run()
            } catch let code as ExitCode {
                exit = code.rawValue
            }
        }
        return (out.stdout, out.stderr, exit)
    }

    @Test func undoOffATerminalIsNeverAChange() async throws {
        let home = try isolatedHome()
        _ = try await Self.add(home, ["never force-push main"])
        let result = try await Self.undo(home, terminal: false, owner: .authenticated)
        #expect(result.exit == OwnerConfirmation.refusalExitCode)
        #expect(result.stderr.hasPrefix("rv rule undo: taking a rule away makes rv less strict"))
        #expect(try Self.machineRules(home).count == 1)
    }

    @Test func theOwnerTakesTheRuleBack() async throws {
        let home = try isolatedHome()
        _ = try await Self.add(home, ["never force-push main"])
        let result = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(result.exit == 0)
        #expect(result.stdout == "  ✓ Took back: stop git push --force → main.\n")
        #expect(try Self.machineRules(home).isEmpty)
        let again = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(again.exit == 1)
        #expect(again.stderr == "rv rule undo: no rule to take back. Nothing changed.\n")
    }

    @Test func undoRestoresTheSofterRuleItReplaced() async throws {
        let home = try isolatedHome()
        let push: PolicyPredicate = .gitPush(force: .exactly(.force), branch: "main")
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.ask, push))
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.deny, push))
        #expect(try Self.machineRules(home).map(\.verdict) == [.deny])
        _ = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(try Self.machineRules(home).map(\.verdict) == [.ask])
    }

    @Test func aDeclinedOwnerCheckKeepsTheRule() async throws {
        let home = try isolatedHome()
        _ = try await Self.add(home, ["never force-push main"])
        let result = try await Self.undo(home, terminal: true, owner: .cancelled)
        #expect(result.exit == OwnerConfirmation.refusalExitCode)
        #expect(try Self.machineRules(home).count == 1)
    }

    /// last-rule.json can be written by any same-user process: an undo
    /// that would put back a rule for other commands is refused, and the
    /// owner's prompt names the rule put back.
    @Test func aTamperedUndoIsRefusedAndThePromptNamesWhatComesBack() async throws {
        let home = try isolatedHome()
        let push: PolicyPredicate = .gitPush(force: .exactly(.force), branch: "main")
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.ask, push))
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.deny, push))
        var last = try #require(LastRule.load(home: home))
        #expect(RuleText.undoSummary(last).contains(" and put back "))
        last.replaced = PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: "t-allow"), verdict: .allow, predicate: .gitReset(mode: .hard))
        last.save(home: home)
        let result = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(result.exit == 1)
        #expect(result.stderr == "rv rule undo: the saved undo does not match its rule. Nothing changed.\n")
        #expect(try Self.machineRules(home).map(\.verdict) == [.deny])
    }

    @Test func aRuleTheCompilerWillNotSaveIsNotCalledAnAllow() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(
            home, ["x"], compiler: Self.preview(.deny, .gitReset(mode: .hard), allowedToSave: false))
        #expect(result.exit == 1)
        #expect(result.stderr.hasPrefix("rv rule: rv cannot save that rule as it reads. Nothing changed."))
        #expect(try Self.machineRules(home).isEmpty)
    }
}
