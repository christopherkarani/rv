import Foundation
import RVDomain
import RVHooks
import RVPolicy
import RVUndo
import Testing
@testable import RVService
import RVHistory

/// Ask-tier routing: the agent's own prompt where it has one; with no
/// prompt, a run only after rv kept the way back, else the stop.
@Suite("Ask routing")
struct AskRoutingTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test("tiers: branch -D, remote deletes, nested agents and turned-on packs ask; the core stops")
    func tiers() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        func tier(_ command: String) async -> (HookAuthorization, AskTier) {
            let result = await GatedEvaluate().peek(
                command: ShellCommand(rawValue: command), cwd: place.cwd, home: place.lean,
                grants: EphemeralAllowOnceTable(), now: Self.now, allowlist: { .empty })
            return (HookAuthorization.project(result: result, cwd: place.cwd), AskTier.of(result))
        }
        #expect(await tier("git branch -D feature") == (.ask, .ask))
        // Deleting a remote branch from a non-shared branch (from main it is
        // a pinned stop).
        try GitFixture.git(["checkout", "-q", "-b", "work"], in: place.repo)
        #expect(await tier("git push origin --delete feature") == (.ask, .ask))
        #expect(await tier("claude -p 'fix it' --dangerously-skip-permissions") == (.ask, .ask))
        #expect(await tier("codex exec --yolo 'fix it'") == (.ask, .ask))
        #expect(await tier("bash -c 'codex --ask-for-approval never'") == (.ask, .ask))
        #expect(await tier("claude --bare -p 'fix it'") == (.ask, .ask))
        #expect(await tier("CODEX_HOME=/tmp/c codex exec 'fix it'") == (.ask, .ask))
        #expect(await tier("git reset --hard").1 == .stop)
        #expect(await tier("git push --force origin feature").1 == .stop)
        #expect(await tier("git stash clear").1 == .stop)
        #expect(await tier("claude -p 'fix it'").0 == .allow)
        // The ask speaks for the whole command only when no part of it stops.
        #expect(await tier("git branch -D feature && git reset --hard").1 == .stop)
        #expect(await tier("git branch -D feature; git stash clear").1 == .stop)
        #expect(await tier("git branch -D feature && echo done") == (.ask, .ask))
    }

    @Test(
        "no prompt: a branch delete aimed at another repository has no way back and stops",
        arguments: ["git -C %@ branch -D feature", "git --git-dir=%@/.git branch -D feature",
                    "GIT_DIR=%@/.git git branch -D feature", "cd %@ && git branch -D feature"]
    )
    func noPromptOtherRepositoryStops(template: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let other = try GitFixture.repository()
        defer { try? FileManager.default.removeItem(at: other) }
        let command = template.replacingOccurrences(of: "%@", with: other.path)
        let result = await AgentPromptContext.$current.withValue(AgentPrompt.none) {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: command), cwd: place.cwd, home: place.lean,
                grants: EphemeralAllowOnceTable(), now: Self.now, allowlist: { .empty }, host: .hook(.codex))
        }
        #expect(result.decision != .allow, "\(command) must not run without its own way back")
    }

    @Test("a nested-agent launch is read from shell words, not from quoted text")
    func nestedAgentWords() {
        #expect(NestedAgentLaunch.launchesUnprompted(#"claude -p "fix it" --dangerously-skip-permissions"#))
        #expect(NestedAgentLaunch.launchesUnprompted(#"cd x && codex --yolo"#))
        #expect(NestedAgentLaunch.launchesUnprompted(#"bash -c 'codex -a never'"#))
        let launch = "bash -c 'claude --dangerously-skip-permissions'"
        for command in [
            "bash --rcfile /dev/null -c 'codex --yolo'", "bash --norc --init-file /dev/null -c 'codex --yolo'",
            "# note\r\n\(launch)", "# it's\r\n\(launch)", "echo a \\\r\n\(launch)", "echo 'a\u{301}'\u{301}; \(launch)",
            "# it's\ncodex --yolo", "echo $'it\\'s'; codex --yolo", "echo it\\'s; codex --yolo",
        ] {
            #expect(NestedAgentLaunch.launchesUnprompted(command), "\(command)")
        }
        for command in ["bash --rcfile /dev/null -c 'ls'", "bash --norc run.sh", "# codex\r\nls", "echo 'it # codex; codex'"] {
            #expect(NestedAgentLaunch.launchesUnprompted(command) == false, "\(command)")
        }
        #expect(NestedAgentLaunch.launchesUnprompted(#"git commit -m "document codex --yolo""#) == false)
        #expect(NestedAgentLaunch.launchesUnprompted(#"echo 'claude --dangerously-skip-permissions' > notes.md"#) == false)
    }

    @Test("an agent started without rv is read with the settings file it names")
    func nestedAgentSettingsFile() throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        func ask(_ command: String) -> RuleID? {
            NestedAgentLaunch.ask(ShellCommand(rawValue: command), cwd: place.cwd, home: place.lean)?.ruleID
        }
        let file = URL(fileURLWithPath: place.cwd.rawValue).appendingPathComponent("agent.json")
        try Data("{}".utf8).write(to: file)
        #expect(ask("claude --settings agent.json -p x") == nil)
        try Data(#"{"disableAllHooks": true}"#.utf8).write(to: file)
        #expect(ask("claude --settings agent.json -p x") == BuiltinRule.nestedAgentWithoutRV.ruleID)
        #expect(ask("claude --settings \(file.path) -p x") == BuiltinRule.nestedAgentWithoutRV.ruleID)
        #expect(ask("claude --settings none.json -p x") == BuiltinRule.nestedAgentWithoutRV.ruleID)
        // Both at once: the one nothing checks is named.
        #expect(ask("claude --bare --dangerously-skip-permissions -p x") == BuiltinRule.nestedAgentWithoutRV.ruleID)
    }

    /// No asks in the free product (Chris, 18 Dec): no agent's own prompt
    /// is used, in any mode.
    @Test("no agent prompt is used, in any mode")
    func prompts() {
        for mode in [nil, "default", "auto", "acceptEdits", "plan", "dontAsk", "bypassPermissions"] {
            #expect(AgentPrompt.of(host: .claude, permissionMode: mode) == AgentPrompt.none, "\(mode ?? "nil")")
        }
        #expect(AgentPrompt.of(host: .cursor, permissionMode: nil) == AgentPrompt.none)
        #expect(AgentPrompt.of(host: .codex, permissionMode: "default") == AgentPrompt.none)
    }

    @Test("no prompt: branch -D runs once the commit is kept, and rv undo can bring it back")
    func noPromptKeepsBranch() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let tip = try GitFixture.git(["rev-parse", "refs/heads/feature"], in: place.repo)
        let result = await AgentPromptContext.$current.withValue(AgentPrompt.none) {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: "git branch -D feature"), cwd: place.cwd, home: place.lean,
                grants: EphemeralAllowOnceTable(), now: Self.now, allowlist: { .empty }, host: .hook(.codex))
        }
        #expect(result.decision == .allow)
        let store = UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: place.lean))
        let kept = store.list().first { $0.reason == .asked }
        #expect(kept?.kind == .git)
        #expect(kept?.git?.head == tip)
    }

    @Test("no prompt and no way back: the remote delete stops")
    func noPromptNoWayBackStops() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        try GitFixture.git(["checkout", "-q", "-b", "work"], in: place.repo)
        let result = await AgentPromptContext.$current.withValue(AgentPrompt.none) {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: "git push origin --delete feature"), cwd: place.cwd,
                home: place.lean, grants: EphemeralAllowOnceTable(), now: Self.now, allowlist: { .empty },
                host: .hook(.codex))
        }
        if case .deny = result.decision {} else { Issue.record("must stop, got \(result.decision)") }
    }

    @Test("a missing branch has no way back: it stops")
    func noPromptMissingBranchStops() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let result = await AgentPromptContext.$current.withValue(AgentPrompt.none) {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: "git branch -D nope"), cwd: place.cwd, home: place.lean,
                grants: EphemeralAllowOnceTable(), now: Self.now, allowlist: { .empty }, host: .hook(.codex))
        }
        if case .deny = result.decision {} else { Issue.record("must stop, got \(result.decision)") }
    }

    @Test("the native prompt is left to the hook door: rvd still denies")
    func nativeStaysDeny() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let result = await AgentPromptContext.$current.withValue(AgentPrompt.native) {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: "git branch -D feature"), cwd: place.cwd, home: place.lean,
                grants: EphemeralAllowOnceTable(), now: Self.now, allowlist: { .empty }, host: .hook(.claude))
        }
        if case .deny = result.decision {} else { Issue.record("must deny, got \(result.decision)") }
        #expect(try GitFixture.git(["rev-parse", "--verify", "-q", "refs/heads/feature"], in: place.repo).isEmpty == false)
    }

    // MARK: The hook wire

    static func branchDelete() -> EvaluationResult {
        let deny = Deny(
            ruleID: RuleID(pack: .coreGit, pattern: "branch-force-delete"),
            reason: "git branch deletion or forced ref updates require explicit user approval.")
        return EvaluationResult(outcome: .deny(deny, matched: nil), matchingView: "git branch -D feature")
    }

    static func world(_ result: EvaluationResult) -> HookEvaluateWorld {
        HookEvaluateWorld(
            evaluate: { _, _ in result },
            evaluateFile: { _, _ in EvaluationResult(outcome: .plain) },
            mintOnDeny: { _, _ in nil },
            recordHostAsk: { _, _ in })
    }

    static func claudeStdin(mode: String) -> String {
        #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git branch -D feature"},"cwd":"/tmp/ws","session_id":"s1","permission_mode":"\#(mode)"}"#
    }

    /// No asks in the free product (Chris, 18 Dec): Claude Code gets the
    /// plain stop in every permission mode, never its own prompt.
    @Test("Claude Code gets the plain stop in every mode, never its own prompt")
    func claudeGetsStopNotAsk() async {
        for mode in ["default", "acceptEdits", "dontAsk", "plan"] {
            let wire = await hookWire(host: .claude, stdin: Self.claudeStdin(mode: mode), world: Self.world(Self.branchDelete()))
            #expect(wire.stdout.contains(#""permissionDecision":"deny""#), "\(mode): \(wire.stdout)")
            #expect(wire.stdout.contains(#""permissionDecision":"ask""#) == false, "\(mode)")
            #expect(wire.stdout.contains(#""permissionDecisionReason":"✕ rv stopped this · "#), "\(mode)")
            #expect(wire.exitCode == 0)
        }
    }

    @Test("Cursor gets no prompt: the stop rvd sent, never a permission ask")
    func cursorGetsStop() async {
        let stdin =
            #"{"hook_event_name":"beforeShellExecution","command":"git branch -D feature","cwd":"/tmp/ws","conversation_id":"c1"}"#
        let wire = await hookWire(host: .cursor, stdin: stdin, world: Self.world(Self.branchDelete()))
        #expect(wire.stdout.contains(#""permission":"deny""#), "\(wire.stdout)")
        #expect(wire.stdout.contains(#""permission":"ask""#) == false)
    }

    @Test("Claude Code in bypass mode and Codex get no prompt: the stop rvd sent")
    func noPromptGetsStop() async {
        let bypass = await hookWire(
            host: .claude, stdin: Self.claudeStdin(mode: "bypassPermissions"), world: Self.world(Self.branchDelete()))
        #expect(bypass.stdout.contains(#""permissionDecision":"deny""#))
        let codexStdin =
            #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git branch -D feature"},"cwd":"/tmp/ws","session_id":"s1"}"#
        let codex = await hookWire(host: .codex, stdin: codexStdin, world: Self.world(Self.branchDelete()))
        #expect(codex.stdout.contains("ask") == false || codex.stdout.contains("block"))
        #expect(codex.exitCode == 2)
    }

    @Test("a stop-tier deny never becomes a prompt")
    func stopTierStaysStop() async {
        let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "r")
        let reset = EvaluationResult(outcome: .deny(deny, matched: nil), matchingView: "git reset --hard")
        let wire = await hookWire(host: .claude, stdin: Self.claudeStdin(mode: "default"), world: Self.world(reset))
        #expect(wire.stdout.contains(#""permissionDecision":"deny""#))
    }
}
