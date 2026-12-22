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
        terminal: Bool = false, owner: UIAuthenticationOutcome? = nil
    ) async throws -> (stdout: String, stderr: String, exit: Int32) {
        let out = CLIOutputCapture()
        var exit: Int32 = 0
        try await withCLIProcess(
            home: home, stdinIsTTY: terminal, stdoutIsTTY: terminal, workspacePath: home.rawValue,
            ownerAuthOutcome: owner, englishCompiler: compiler, output: out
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

    /// Q4: an agent's rule (no owner check at a terminal) applies at once
    /// and ends on its own in an hour; the owner's command to keep it is last.
    @Test func anAgentsRuleIsSavedForAnHour() async throws {
        let home = try isolatedHome()
        let before = Date()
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

              ✓ Saved. Stricter rules apply right away.
              It ends on its own in an hour. To keep it, you type:
              → rv rule keep typed.git:force-push-main

            """)
        let rule = try #require(try Self.machineRules(home).first)
        #expect(rule.predicate == .gitPush(force: .exactly(.force), branch: "main"))
        let end = try #require(rule.expiresAt)
        #expect(abs(end.timeIntervalSince(before) - 3600) < 5)
        // The evaluator reads it now, and not after it ends.
        let document = try PolicyWorkspace(home: home).loadMachineDocument()
        #expect(document.typedRules(origin: .machine).count == 1)
        #expect(document.typedRules(origin: .machine, at: end).isEmpty)
    }

    /// The owner at a terminal, with the owner check: the rule is for good.
    @Test func theOwnersRuleIsForGood() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(home, ["never force-push main"], terminal: true, owner: .authenticated)
        #expect(result.exit == 0)
        #expect(result.stdout.hasSuffix("""
              ✓ git push origin main

              ✓ Saved. Stricter rules apply right away.  undo: rv rule undo

            """))
        #expect(try Self.machineRules(home).map(\.expiresAt) == [nil])
    }

    @Test func aDeclinedOwnerCheckAtATerminalSavesNothing() async throws {
        let home = try isolatedHome()
        let result = try await Self.add(home, ["never force-push main"], terminal: true, owner: .cancelled)
        #expect(result.exit == OwnerConfirmation.refusalExitCode)
        #expect(try Self.machineRules(home).isEmpty)
    }

    /// An agent's rule never replaces a softer rule the owner saved: when
    /// it ended, nothing would be left.
    @Test func anAgentsRuleOverTheOwnersSofterRuleWaitsForTheOwner() async throws {
        let home = try isolatedHome()
        let push: PolicyPredicate = .gitPush(force: .exactly(.force), branch: "main")
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.ask, push), terminal: true, owner: .authenticated)
        let result = try await Self.add(home, ["never force-push main"])
        #expect(result.exit == OwnerConfirmation.refusalExitCode)
        #expect(result.stdout.hasSuffix("""

              ⏺ asks  this rule: you decide
              A softer rule you saved covers these commands; an agent's rule would replace it, so nothing changed.
              To save it, you type:
              → rv rule "never force-push main"

            """))
        #expect(try Self.machineRules(home).map(\.verdict) == [.ask])
    }

    // MARK: keep

    static func keep(_ home: HomeDirectory, _ id: String, terminal: Bool, owner: UIAuthenticationOutcome? = nil)
        async throws -> (stdout: String, stderr: String, exit: Int32)
    {
        let out = CLIOutputCapture()
        var exit: Int32 = 0
        try await withCLIProcess(
            home: home, stdinIsTTY: terminal, stdoutIsTTY: terminal, workspacePath: home.rawValue,
            ownerAuthOutcome: owner, output: out
        ) {
            do {
                var command = try RuleKeep.parse([id])
                try await command.run()
            } catch let code as ExitCode {
                exit = code.rawValue
            }
        }
        return (out.stdout, out.stderr, exit)
    }

    @Test func onlyTheOwnerKeepsAnAgentsRule() async throws {
        let home = try isolatedHome()
        _ = try await Self.add(home, ["never force-push main"])
        let agent = try await Self.keep(home, "typed.git:force-push-main", terminal: false, owner: .authenticated)
        #expect(agent.exit == OwnerConfirmation.refusalExitCode)
        #expect(agent.stderr.hasPrefix("rv rule keep: keeping a rule for good can stop every agent"))
        #expect(try Self.machineRules(home).first?.expiresAt != nil)
        let declined = try await Self.keep(home, "typed.git:force-push-main", terminal: true, owner: .cancelled)
        #expect(declined.exit == OwnerConfirmation.refusalExitCode)
        #expect(try Self.machineRules(home).first?.expiresAt != nil)
        let kept = try await Self.keep(home, "typed.git:force-push-main", terminal: true, owner: .authenticated)
        #expect(kept.exit == 0)
        #expect(kept.stdout == "  ✓ Kept: stop git push --force → main. It no longer ends on its own.\n")
        #expect(try Self.machineRules(home).map(\.expiresAt) == [nil])
        let again = try await Self.keep(home, "typed.git:force-push-main", terminal: true, owner: .authenticated)
        #expect(again.exit == 1)
        #expect(again.stderr == "rv rule keep: no rule typed.git:force-push-main is waiting to end. Nothing changed.\n")
    }

    @Test func theDefaultSubcommandTakesTheSentence() throws {
        let parsed = try RuleCommand.parseAsRoot(["never force-push main"])
        #expect((parsed as? RuleAdd)?.sentence == "never force-push main")
        #expect(try RuleCommand.parseAsRoot(["undo"]) is RuleUndo)
        #expect(try RuleCommand.parseAsRoot(["keep", "typed.git:x"]) is RuleKeep)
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

    /// An agent's save to the healthy machine layer also reads the repo
    /// layer's cooldowns, so the message names the repo file that is broken.
    @Test func aBrokenOtherLayerIsNamed() async throws {
        let home = try isolatedHome()
        let repo = URL(fileURLWithPath: home.rawValue, isDirectory: true).appendingPathComponent(".rv", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try Data("schema_version = 1\n[[rule\n".utf8).write(to: repo.appendingPathComponent("policy.toml"))
        let result = try await Self.add(home, ["never force-push main"])
        #expect(result.exit == 1)
        #expect(result.stderr.contains("a policy file does not load. Nothing changed."))
        #expect(result.stderr.contains(".rv/policy.toml:2"))
        #expect(result.stderr.contains("cannot be written") == false)
        #expect(try Self.machineRules(home).isEmpty)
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
        let result = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(result.stdout == "  ✓ Took back: stop git push --force → main.\n  Put back: ask git push --force → main.\n")
        #expect(try Self.machineRules(home).map(\.verdict) == [.ask])
    }

    @Test func aDeclinedOwnerCheckKeepsTheRule() async throws {
        let home = try isolatedHome()
        _ = try await Self.add(home, ["never force-push main"])
        let result = try await Self.undo(home, terminal: true, owner: .cancelled)
        #expect(result.exit == OwnerConfirmation.refusalExitCode)
        #expect(try Self.machineRules(home).count == 1)
    }

    /// last-rule.json is only a pointer any same-user process can write:
    /// undo follows the revision log, so a forged file cannot take back a
    /// rule its save did not add, nor put back a rule it names.
    @Test func aForgedUndoRecordIsRefused() async throws {
        let home = try isolatedHome()
        let push: PolicyPredicate = .gitPush(force: .exactly(.force), branch: "main")
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.ask, push), terminal: true, owner: .authenticated)
        let owners = try #require(try Self.machineRules(home).first)
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.deny, .gitReset(mode: .hard)))
        var last = try #require(LastRule.load(home: home))
        // Point it at the owner's own rule.
        last.rule = owners
        #expect(last.save(home: home))
        let result = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(result.exit == 1)
        #expect(result.stderr.hasPrefix("rv rule undo: the policy changed since rv rule saved"))
        #expect(try Self.machineRules(home).count == 2)
        // An older revision is not the head either.
        last = try #require(LastRule.load(home: home))
        last.rule = try #require(try Self.machineRules(home).last)
        last.revision -= 1
        #expect(last.save(home: home))
        #expect(try await Self.undo(home, terminal: true, owner: .authenticated).exit == 1)
        #expect(try Self.machineRules(home).count == 2)
    }

    /// A save after rv rule's moves the head: nothing to take back.
    @Test func undoOnlyWhileItsSaveIsTheHead() async throws {
        let home = try isolatedHome()
        _ = try await Self.add(home, ["never force-push main"])
        let record = try #require(LastRule.load(home: home))
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.deny, .gitReset(mode: .hard)))
        #expect(record.save(home: home))
        let result = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(result.exit == 1)
        #expect(try Self.machineRules(home).count == 2)
    }

    /// The owner's stricter rule over an allow: undo never puts the allow back.
    @Test func undoNeverPutsBackAnAllow() async throws {
        let home = try isolatedHome()
        let reset: PolicyPredicate = .gitReset(mode: .hard)
        try PolicyWorkspace(home: home).upsert(
            PolicyDocumentRule(id: RuleID(pack: .typedGit, pattern: "t-allow"), verdict: .allow, predicate: reset),
            layer: .machine)
        _ = try await Self.add(home, ["x"], compiler: Self.preview(.deny, reset), terminal: true, owner: .authenticated)
        #expect(try Self.machineRules(home).map(\.verdict) == [.deny])
        let result = try await Self.undo(home, terminal: true, owner: .authenticated)
        #expect(result.exit == 0)
        #expect(result.stdout == "  ✓ Took back: stop git reset --hard.\n  The allow rule it replaced is not put back.\n")
        #expect(try Self.machineRules(home).isEmpty)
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
