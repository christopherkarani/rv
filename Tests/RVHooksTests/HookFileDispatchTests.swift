import Foundation
import Synchronization
import Testing
import RVDomain
@testable import RVHooks

private final class EvaluateProbe: Sendable {
    private let state = Mutex<State>(State())

    private struct State: Sendable {
        var commands: [String] = []
        var files: [String] = []
    }

    var commands: [String] { state.withLock { $0.commands } }
    var files: [String] { state.withLock { $0.files } }

    func evaluate(_ command: ShellCommand, _: WorkingDirectory?) -> EvaluationResult {
        state.withLock { $0.commands.append(command.rawValue) }
        return EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                    reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
                ),
                matched: nil
            )
        )
    }

    func evaluateFile(_ action: FileToolAction, _: WorkingDirectory?) -> EvaluationResult {
        state.withLock { $0.files.append(action.path.rawValue) }
        if action.path.isEmpty {
            Issue.record("evaluateFile should not run for empty path")
        }
        if let rule = SecretPathCatalog.dayOne.firstMatch(of: action.path.rawValue) {
            let ruleID = RuleID(pack: .coreSecrets, pattern: rule.pattern)
            let matched = RuleMatch(
                ruleID: ruleID,
                severity: .high,
                reason: rule.reason
            )
            return EvaluationResult(
                outcome: .deny(
                    Deny(ruleID: ruleID, reason: rule.reason),
                    matched: matched
                )
            )
        }
        return EvaluationResult(outcome: .plain)
    }
}

@Test func hookDispatch_fileToolDoesNotCallPackEvaluate() async {
    let probe = EvaluateProbe()
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/tmp/rv-oracle/.env"}}
    """
    let wire = await hookWire(
        host: .claude,
        stdin: stdin,
        world: hookWorld(
            evaluate: { command, cwd in probe.evaluate(command, cwd) },
            evaluateFile: { action, cwd in probe.evaluateFile(action, cwd) }
        )
    )
    #expect(probe.commands.isEmpty)
    #expect(probe.files == ["/tmp/rv-oracle/.env"])
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("core.secrets"))
}

@Test func hookDispatch_emptyFilePathDeniesWithoutEvaluate() async {
    let probe = EvaluateProbe()
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{}}
    """
    let wire = await hookWire(
        host: .claude,
        stdin: stdin,
        world: hookWorld(
            evaluate: { command, cwd in probe.evaluate(command, cwd) },
            evaluateFile: { action, cwd in probe.evaluateFile(action, cwd) }
        )
    )
    #expect(probe.commands.isEmpty)
    #expect(probe.files.isEmpty)
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("the request carried no command"))
}

@Test func hookDispatch_omittedEvaluateFileFailClosesIncomplete() async {
    let probe = EvaluateProbe()
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/tmp/rv-oracle/.env"}}
    """
    let wire = await hookWire(
        host: .claude,
        stdin: stdin,
        world: hookWorld { command, cwd in probe.evaluate(command, cwd) }
    )
    #expect(probe.commands.isEmpty)
    #expect(probe.files.isEmpty)
    #expect(wire.stdout.contains(indeterminateStopWhy(.corePacksUnavailable)))
    #expect(wire.stdout.contains("rv.indeterminate") == false)
}

@Test func hookDispatch_shellResetHardStillEvaluates() async {
    let probe = EvaluateProbe()
    let stdin = """
    {"hookEventName":"pre_tool_use","toolName":"run_terminal_command","toolInput":{"command":"git reset --hard"}}
    """
    let wire = await hookWire(
        host: .grok,
        stdin: stdin,
        world: hookWorld(
            evaluate: { command, cwd in probe.evaluate(command, cwd) },
            evaluateFile: { action, cwd in probe.evaluateFile(action, cwd) }
        )
    )
    #expect(probe.commands == ["git reset --hard"])
    #expect(probe.files.isEmpty)
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
}

// MARK: - One call, several files

private func patchOf(_ files: String) -> String {
    #"{"hook_event_name":"PreToolUse","tool_name":"apply_patch","cwd":"/w","tool_input":{"command":"\#(files)"}}"#
}

private func codexWire(_ stdin: String, _ probe: EvaluateProbe) async -> HookWire {
    await hookWire(
        host: .codex,
        stdin: stdin,
        world: hookWorld(
            evaluate: { command, cwd in probe.evaluate(command, cwd) },
            evaluateFile: { action, cwd in probe.evaluateFile(action, cwd) }
        )
    )
}

@Test func hookDispatch_aPatchRunsOnlyWhenEveryFileMay() async {
    let probe = EvaluateProbe()
    let wire = await codexWire(patchOf(#"*** Update File: a.py\n*** Add File: b.py\n*** Delete File: c.py"#), probe)
    #expect(probe.files == ["a.py", "b.py", "c.py"])
    #expect(probe.commands.isEmpty)
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.isEmpty)
}

@Test func hookDispatch_theFirstFileThatStopsAnswersForThePatch() async {
    let probe = EvaluateProbe()
    let wire = await codexWire(patchOf(#"*** Update File: a.py\n*** Update File: .env\n*** Add File: c.py"#), probe)
    #expect(probe.files == ["a.py", ".env"])
    #expect(wire.exitCode == 2)
    #expect(wire.stdout.contains("\"decision\":\"block\""))
    #expect(wire.stdout.contains(".env"))
}

@Test func hookDispatch_aPatchThatNamesNoFileIsStopped() async {
    let probe = EvaluateProbe()
    let wire = await codexWire(patchOf(#"*** Begin Patch\n*** End Patch"#), probe)
    #expect(probe.files.isEmpty)
    #expect(wire.exitCode == 2)
    #expect(wire.stdout.contains("the request named no file"))
}

/// Without an answer for a file, the whole call stops.
@Test func hookDispatch_aPatchStopsWhenAFileCannotBeJudged() async {
    let probe = EvaluateProbe()
    let wire = await hookWire(
        host: .codex,
        stdin: patchOf(#"*** Update File: a.py\n*** Update File: b.py"#),
        world: hookWorld { command, cwd in probe.evaluate(command, cwd) }
    )
    #expect(wire.exitCode == 2)
    #expect(wire.stdout.contains(indeterminateStopWhy(.corePacksUnavailable)))
}
