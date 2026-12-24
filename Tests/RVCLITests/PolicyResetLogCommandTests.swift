import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVIPC
import RVPolicy
@testable import RVCLI

/// `rv policy reset-log`: the way out when the machine policy history is
/// lost or damaged, which every policy save refuses to write past.
@Suite("PolicyResetLogCommand")
struct PolicyResetLogCommandTests {
    @Test func aSaveThatMeetsALostLogNamesTheWayOut() async throws {
        try await withRollbackFixture { fixture in
            try fixture.saveMachine([denyPush])
            try FileManager.default.removeItem(at: fixture.store.machineRevisionsURL)
            let share = fixture.workspace.appendingPathComponent("share.toml")
            try PolicyDocumentTOML.render(PolicyDocument(rules: [denyReset])).write(
                to: share, atomically: true, encoding: .utf8)
            let before = try fixture.snapshot()

            let apply = try await run(Policy.Apply.parse([share.path, "--save"]), fixture, exit: ExitCode(1))
            #expect(
                apply.stderr
                    == "✕ The policy history is missing, so rv can't save a rule; nothing was changed.\n\n"
                    + "  See it and start it over:\n    rv policy reset-log\n")
            let list = try await run(Policy.List.parse([]), fixture, exit: ExitCode(1))
            #expect(list.stderr.hasPrefix("✕ The policy revision log is missing.\n"))
            #expect(list.stderr.hasSuffix("    rv policy reset-log\n"))
            #expect(try fixture.snapshot() == before)

            _ = try await run(PolicyResetLogCommand.parse(["--save"]), fixture)
            _ = try await run(Policy.Apply.parse([share.path, "--save"]), fixture)
            #expect(try fixture.session.loadMachineDocument().rules.count == 2)
            #expect(try fixture.session.listRevisions(layer: .machine).map(\.revision) == [1, 2])
        }
    }

    @Test func previewShowsTheRulesAndWritesNothing() async throws {
        try await withRollbackFixture { fixture in
            try fixture.saveMachine([denyPush])
            try FileManager.default.removeItem(at: fixture.store.machineRevisionsURL)
            let before = try fixture.snapshot()

            let shown = try await run(PolicyResetLogCommand.parse([]), fixture)
            #expect(
                shown.stdout == """
                    policy history: missing
                      start over at r1 from the machine rules in use now (1):
                        \(formatDocumentRule(denyPush))
                      the rules stay as they are; earlier revisions can't be restored after this
                    preview only: nothing was written; add --save to start over

                    """)
            let robot = try await run(PolicyResetLogCommand.parse(["--json"]), fixture)
            let json = try #require(
                JSONSerialization.jsonObject(with: Data(robot.stdout.utf8)) as? [String: Any])
            #expect(json["schema"] as? String == "rv.policy.reset-log.v1")
            #expect(json["outcome"] as? String == "preview")
            #expect(json["history"] as? String == "missing")
            #expect(json["rule_count"] as? Int == 1)
            #expect(try fixture.snapshot() == before)
        }
    }

    @Test func saveTakesTheOwnerCheck() async throws {
        try await withRollbackFixture { fixture in
            try fixture.saveMachine([denyPush])
            try FileManager.default.removeItem(at: fixture.store.machineRevisionsURL)
            let before = try fixture.snapshot()
            let output = CLIOutputCapture()
            try await withCLIProcess(home: fixture.home, workspacePath: fixture.workspace.path, output: output) {
                await #expect(throws: ExitCode(OwnerConfirmation.refusalExitCode)) {
                    try await PolicyResetLogCommand.parse(["--save"]).run()
                }
            }
            #expect(output.stderr.hasSuffix("needs owner authentication, which was not given.\n"))
            #expect(try fixture.snapshot() == before)
        }
    }

    @Test func anIntactHistoryIsLeftAlone() async throws {
        try await withRollbackFixture { fixture in
            try fixture.saveMachine([denyPush])
            try fixture.saveMachine([denyPush, denyReset])
            let before = try fixture.snapshot()
            let output = try await run(PolicyResetLogCommand.parse(["--save"]), fixture)
            #expect(output.stdout == "the policy history is intact; nothing to start over\n")
            #expect(try fixture.snapshot() == before)
        }
    }

    /// The owner approved the rules the preview printed. Other rules on disk
    /// by the time they answer are not sealed as history.
    @Test func rulesThatChangedDuringTheOwnerCheckAreNotSealed() async throws {
        try await withRollbackFixture { fixture in
            try fixture.saveMachine([denyPush])
            try FileManager.default.removeItem(at: fixture.store.machineRevisionsURL)
            let output = CLIOutputCapture()
            try await withCLIProcess(
                home: fixture.home, workspacePath: fixture.workspace.path,
                ownerAuthOutcome: .authenticated, output: output
            ) {
                await #expect(throws: ExitCode(1)) {
                    try await PolicyResetLogRun.execute(session: fixture.session, save: true, robot: false) { summary in
                        try PolicyDocumentTOML.render(PolicyDocument(rules: [])).write(
                            to: fixture.store.machineFileURL, atomically: true, encoding: .utf8)
                        return try await OwnerConfirmation.require(summary)
                    }
                }
            }
            #expect(output.stderr.hasPrefix("✕ The policy changed while you were asked; nothing was changed.\n"))
            #expect(try fixture.store.machineLogCondition() == .missing)
        }
    }

    @Test func aPolicyFileThatDoesNotParseIsNotSealed() async throws {
        try await withRollbackFixture { fixture in
            try fixture.saveMachine([denyPush])
            try FileManager.default.removeItem(at: fixture.store.machineRevisionsURL)
            try "not toml".write(to: fixture.store.machineFileURL, atomically: true, encoding: .utf8)
            let output = try await run(PolicyResetLogCommand.parse(["--save"]), fixture, exit: ExitCode(1))
            #expect(output.stderr.contains("policy.toml"))
            #expect(try fixture.store.machineLogCondition() == .missing)
        }
    }

    /// One command with the owner's word given, and what it printed.
    private func run(
        _ command: some AsyncParsableCommand, _ fixture: RollbackFixture, exit: ExitCode? = nil
    ) async throws -> CLIOutputCapture {
        let output = CLIOutputCapture()
        try await withCLIProcess(
            home: fixture.home, workspacePath: fixture.workspace.path,
            ownerAuthOutcome: .authenticated, output: output
        ) {
            var command = command
            guard let exit else { return try await command.run() }
            do {
                try await command.run()
                Issue.record("ran, expected \(exit)")
            } catch let code as ExitCode {
                #expect(code == exit)
            }
        }
        return output
    }
}

private let denyPush = PolicyDocumentRule(
    id: RuleID(pack: .coreGit, pattern: "force-push-main"),
    verdict: .deny,
    predicate: .gitPush(force: .exactly(.force), branch: "main")
)

private let denyReset = PolicyDocumentRule(
    id: RuleID(pack: .typedGit, pattern: "reset"),
    verdict: .deny,
    predicate: .gitReset(mode: .hard)
)
