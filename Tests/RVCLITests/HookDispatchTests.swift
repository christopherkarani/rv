import Foundation
#if canImport(Darwin)
import Darwin
#endif
import Testing
import RVDomain
import RVHooks
import RVTheme
import Synchronization
@testable import RVCLI

@Test func hookDispatch_matchesHookButNotHelpOrOtherCommands() {
    #expect(HookDispatch.matches(["hook"]))
    #expect(HookDispatch.matches(["hook", "--help"]) == false)
    #expect(HookDispatch.matches(["test"]) == false)
}

@Test func hookDispatch_matchesSkipsHelpDispatchPaths() {
    #expect(HookDispatch.matches(["hook", "-h"]) == false)
    #expect(HookDispatch.matches(["hook", "--host", "pi", "--help"]) == false)
    #expect(HookDispatch.matches(["hook", "--host=grok", "--help"]) == false)
    #expect(HookDispatch.matches(["help", "hook"]) == false)
    #expect(HelpDispatch.topic(arguments: ["hook", "--help"]) == .hook)
}

@Test func hookDispatch_matchesHostOptions() {
    #expect(HookDispatch.matches(["hook", "--host", "grok"]))
    #expect(HookDispatch.matches(["hook", "--host=pi"]))
    #expect(HookDispatch.matches(["hook", "--host", "opencode"]))
    #expect(HookDispatch.matches(["hook", "--host", "claude"]))
    #expect(HookDispatch.matches(["hook", "--host=claude"]))
    #expect(HookDispatch.matches(["hook", "--host", "openclaw"]))
    #expect(HookDispatch.matches(["hook", "--host=openclaw"]))
    #expect(HookDispatch.matches(["hook", "--host", "hermes"]))
    #expect(HookDispatch.matches(["hook", "--host=hermes"]))
    #expect(HookDispatch.matches(["hook", "--host", "codex"]))
    #expect(HookDispatch.matches(["hook", "--host=codex"]))
    #expect(HookDispatch.matches(["hook", "--host", "cursor"]))
    #expect(HookDispatch.matches(["hook", "--host=cursor"]))
}

@Test func hookDispatch_parsesHostTheSameAsHook() throws {
    #expect(try HookDispatch.parse([]).host == .grok)
    #expect(try HookDispatch.parse(["--host", "grok"]).host == .grok)
    #expect(try HookDispatch.parse(["--host=grok"]).host == .grok)
    #expect(try HookDispatch.parse(["--host", "pi"]).host == .pi)
    #expect(try HookDispatch.parse(["--host=opencode"]).host == .opencode)
    #expect(try HookDispatch.parse(["--host", "claude"]).host == .claude)
    #expect(try HookDispatch.parse(["--host=claude"]).host == .claude)
    #expect(try HookDispatch.parse(["--host", "openclaw"]).host == .openclaw)
    #expect(try HookDispatch.parse(["--host=openclaw"]).host == .openclaw)
    #expect(try HookDispatch.parse(["--host", "hermes"]).host == .hermes)
    #expect(try HookDispatch.parse(["--host=hermes"]).host == .hermes)
    #expect(try HookDispatch.parse(["--host", "codex"]).host == .codex)
    #expect(try HookDispatch.parse(["--host=codex"]).host == .codex)
    #expect(try HookDispatch.parse(["--host", "cursor"]).host == .cursor)
    #expect(try HookDispatch.parse(["--host=cursor"]).host == .cursor)
}

@Test func hookDispatch_invalidHost_doesNotEvaluate() async {
    let probe = DispatchEvaluateProbe()
    await #expect(throws: (any Error).self) {
        _ = try await HookDispatch.run(
            arguments: ["--host", "unknown"],
            stdin: grokBashStdin("git reset --hard"),
            world: hookWorld { command, _ in
                probe.record(command)
            }
        )
    }
    #expect(probe.commands.isEmpty)
}

@Test func hookDispatch_equalsHostForm_allowsStashDrop() async throws {
    let outcome = try await HookDispatch.run(
        arguments: ["--host=grok"],
        stdin: grokBashStdin("git stash drop"),
        world: hookWorld(evaluate: inProcessEvaluate)
    )
    #expect(outcome.stdout.isEmpty)
    #expect(outcome.exitCode == 0)
}

private final class DispatchEvaluateProbe: Sendable {
    private let box = Mutex<[String]>([])

    var commands: [String] { box.withLock { $0 } }

    func record(_ command: ShellCommand) -> EvaluationResult {
        box.withLock { $0.append(command.rawValue) }
        return EvaluationResult(outcome: .plain)
    }
}

private func grokBashStdin(_ command: String) -> String {
    """
    {"hookEventName":"pre_tool_use","toolName":"Bash","toolInput":{"command":\(dispatchJSONFragment(command))}}
    """
}

private func dispatchJSONFragment(_ value: String) -> String {
    guard
        let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
        let text = String(data: data, encoding: .utf8)
    else {
        return "\"\""
    }
    return text
}

private func inProcessEvaluate(_ command: ShellCommand, cwd: WorkingDirectory?) async -> EvaluationResult {
    do {
        let client = try isolatedClient(transport: nil)
        return await client.evaluateResult(command: command, cwd: cwd)
    } catch {
        return EvaluationResult(outcome: .indeterminate(.corePacksUnavailable))
    }
}
