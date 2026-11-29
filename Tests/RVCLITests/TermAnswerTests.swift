import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVHistory
import RVIPC
import RVPolicy
import RVTerm
@testable import RVCLI
@testable import RVService

/// J3 end to end in one process: Needs you reads what an agent filed, `a`
/// and `d` run the same `rv proposals approve|reject` a person types, and
/// rvd's own owner check (a test double for its prompt) decides. Nothing
/// reaches a live rvd or `~/.config/rv`.
@Suite("rv term answers")
struct TermAnswerTests {
    typealias Proposals = ProposalsCommandTests

    /// An agent files `rv allowlist add core.git:reset-hard`: proposal p-1.
    static func filed(approve: Bool) async throws -> Proposals.Fixture {
        let fixture = try Proposals.fixture(approve: approve)
        _ = try await Proposals.run(fixture, terminal: false) {
            let command = try AllowlistAdd.parse(["core.git:reset-hard", "--reason", "rebasing the release branch"])
            try await command.run()
        }
        return fixture
    }

    static func state(_ fixture: Proposals.Fixture, canAnswer: Bool = true) -> (TermState, TermSources) {
        var sources = TermSources(home: fixture.home)
        var state = TermState(now: Date(), mode: .watching, start: .needsYou)
        state.canAnswer = canAnswer
        sources.refresh(&state)
        return (state, sources)
    }

    static func text(_ state: TermState) -> [String] {
        TermScreen.render(state, width: 80, height: 24).map { $0.map(\.text).joined() }
    }

    @Test func needsYouListsTheProposalAnAgentFiled() async throws {
        let fixture = try await Self.filed(approve: true)
        let (state, _) = Self.state(fixture)
        let ask = try #require(state.waiting.first)
        #expect(ask.id == "proposal:p-1")
        #expect(ask.agent == "claude")
        #expect(ask.allow == .run("rv proposals approve p-1"))
        #expect(ask.deny == .run("rv proposals reject p-1"))
        let lines = Self.text(state)
        print(lines.joined(separator: "\n"))
        #expect(lines.contains { $0.contains("⏺ claude asks that rule core.git:reset-hard is allowed") })
        #expect(lines.contains { $0.contains("\u{201C}rebasing the release branch\u{201D}") })
        #expect(lines.contains { $0.contains("a  Approve      d  Deny") })
        #expect(fixture.prompt.shown.isEmpty, "reading Needs you asks rvd nothing")
    }

    @Test func aRunsTheApproveCommandAndRvdsCheckDecides() async throws {
        let fixture = try await Self.filed(approve: true)
        var (state, sources) = Self.state(fixture)
        state.press(.allow, width: 80)
        let taken = state.takeRequest()
        let request = try #require(taken)
        #expect(request.command == "rv proposals approve p-1")
        var outcome: TermAnswerRun.Outcome?
        let run = try await Proposals.run(fixture, terminal: true) { outcome = await TermAnswerRun.perform(request) }
        #expect(outcome == TermAnswerRun.Outcome(ok: true, line: "Approved p-1"))
        #expect(run.stdout.contains("◆ rv  approve this?"), "the same words rv proposals approve prints")
        #expect(fixture.prompt.shown.first?.hasPrefix("approve rv proposal p-1:") == true)
        // The live loop ticks every frame: the answer lands at the current
        // time, so a slow run cannot age the confirmation out before refresh.
        state.tick(Date())
        state.finish(request, ok: true, line: try #require(outcome).line)
        sources.refresh(&state)
        #expect(state.waiting.isEmpty)
        #expect(Self.text(state).contains { $0.contains("✓ Approved p-1") })
        #expect(state.asks.isEmpty, "rvd's own ledger no longer lists it")
    }

    @Test func aDeclinedOwnerCheckChangesNothing() async throws {
        let fixture = try await Self.filed(approve: false)
        var (state, sources) = Self.state(fixture)
        state.press(.allow, width: 80)
        let taken = state.takeRequest()
        let request = try #require(taken)
        var outcome: TermAnswerRun.Outcome?
        let run = try await Proposals.run(fixture, terminal: true) { outcome = await TermAnswerRun.perform(request) }
        #expect(outcome == TermAnswerRun.Outcome(ok: false, line: "p-1 was not approved; nothing changed"))
        #expect(run.exit == 0, "the command's refusal is caught, not passed on")
        #expect(fixture.prompt.shown.count == 1)
        state.finish(request, ok: false, line: try #require(outcome).line)
        sources.refresh(&state)
        #expect(state.waiting.map(\.id) == ["proposal:p-1"])
        #expect(Proposals.allowlist(fixture) == .missing)
    }

    /// The request runs the command's own terminal gate too: off a
    /// terminal it refuses before rvd is asked.
    @Test func offATerminalTheCommandRefusesItself() async throws {
        let fixture = try await Self.filed(approve: true)
        let request = TermRequest(askID: "proposal:p-1", decision: .allow, command: "rv proposals approve p-1")
        var outcome: TermAnswerRun.Outcome?
        let run = try await Proposals.run(fixture, terminal: false) { outcome = await TermAnswerRun.perform(request) }
        #expect(outcome?.ok == false)
        #expect(run.stderr.contains("requires an interactive TTY"))
        #expect(fixture.prompt.shown.isEmpty)
        #expect(Proposals.allowlist(fixture) == .missing)
    }

    @Test func dRunsTheRejectCommand() async throws {
        let fixture = try await Self.filed(approve: true)
        var (state, sources) = Self.state(fixture)
        state.press(.deny, width: 80)
        let taken = state.takeRequest()
        let request = try #require(taken)
        #expect(request.command == "rv proposals reject p-1")
        var outcome: TermAnswerRun.Outcome?
        // rvd's path alone, on every platform; rv term's own owner check
        // before a decline (macOS) is covered by the decline tests below.
        _ = try await Proposals.run(fixture, terminal: true) {
            outcome = await TermAnswerRun.perform(request, declineChecksOwner: false)
        }
        #expect(outcome == TermAnswerRun.Outcome(ok: true, line: "Declined p-1. Nothing changed"))
        sources.refresh(&state)
        #expect(state.asks.isEmpty)
        #expect(Proposals.allowlist(fixture) == .missing)
    }

    @Test func onlyAProposalIDIsEverRun() async {
        let forged = TermRequest(askID: "unlock:abc", decision: .allow, command: "rv proposals approve p-1")
        let outcome = await TermAnswerRun.perform(forged)
        #expect(outcome == TermAnswerRun.Outcome(ok: false, line: "rv term cannot answer this one; nothing changed"))
    }

    @Test func aStopWithAnUnlockCodeShowsTheCodeToType() async throws {
        let home = try isolatedHome()
        let config = RVPolicyPaths.configDirectory(home: home)
        let now = Date()
        #expect(DecisionLog(configDirectory: config).append(DecisionRecord(
            time: now.addingTimeInterval(-5), verdict: .denied, host: .hook(.claude), tool: .bash,
            command: "git push --force origin main", cwd: "~/code/app", rule: "core.git:push-force-long"), now: now))
        let store = AllowOnceStore(baseDirectory: config)
        let minted = await store.mintFromDeny(
            matchingView: MatchingView("git push --force origin main"),
            cwd: try #require(WorkingDirectory(validating: home.rawValue + "/code/app")),
            ruleID: RuleID(rawValue: "core.git:push-force-long"), now: now.addingTimeInterval(-5))
        #expect(minted != nil)
        var sources = TermSources(home: home)
        var state = TermState(now: now, start: .needsYou)
        state.canAnswer = true
        sources.refresh(&state)
        let ask = try #require(state.waiting.first)
        #expect(ask.kind == "Allow once")
        #expect(ask.agent == "claude")
        #expect(ask.summary == "asks to run git push --force origin main")
        state.press(.allow, width: 80)
        let next = state.takeRequest()
        #expect(next == nil, "rv keeps only the code's hash: nothing to redeem from here")
        #expect(Self.text(state).contains { $0.contains("→ rv unlock <code>") })
        state.press(.deny, width: 80)
        #expect(state.waiting.isEmpty)
        #expect(await store.list(now: now).map(\.kind) == [.pending], "d leaves the code as it was")
    }

    @Test func theJudgeInShadowKeepsStartGuardingClosed() throws {
        let home = try isolatedHome()
        let sources = TermSources(home: home)
        #expect(sources.guardOffer() == .closed)
        let config = RVPolicyPaths.configDirectory(home: home)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"judge":{"mode":"live"}}"#.utf8).write(to: config.appendingPathComponent("config.json"))
        #expect(sources.guardOffer() == .comesNext)
        try Data(#"{"judge":{"mode":"shadow"}}"#.utf8).write(to: config.appendingPathComponent("config.json"))
        #expect(sources.guardOffer() == .closed)
    }

    // MARK: - Review fixes (H1, M1, L1, L2)

    /// `Proposals.run` with a scripted device-owner check, for `d`'s.
    static func run(
        _ fixture: Proposals.Fixture, ownerAuth: UIAuthenticationOutcome?, _ body: () async throws -> Void
    ) async throws -> (stdout: String, stderr: String) {
        let out = CLIOutputCapture()
        var context = CLIProcess.Context(
            home: fixture.home, environment: [:], stdinIsTTY: true, stdoutIsTTY: true,
            workspacePath: fixture.home.rawValue + "/code/app", ownerAuthOutcome: ownerAuth, output: out.sink)
        context.proposalService = fixture.rvd
        let now = fixture.now
        context.now = { now }
        try await CLIProcess.$context.withValue(context) { try await body() }
        return (out.stdout, out.stderr)
    }

    static let decline = TermRequest(askID: "proposal:p-1", decision: .deny, command: "rv proposals reject p-1")

    @Test func anAgentsTerminalCannotAnswer() {
        #expect(Term.canAnswer(interactive: true, ownerTerminal: true, environment: ["TERM": "xterm-256color"]))
        for marker in ["CLAUDECODE", "CODEX_SANDBOX", "CURSOR_AGENT", "GEMINI_CLI", "CLINE_TASK_ID", "WINDSURF_SESSION"] {
            #expect(Term.canAnswer(interactive: true, ownerTerminal: true, environment: [marker: "1"]) == false, "\(marker)")
        }
        #expect(Term.canAnswer(interactive: true, ownerTerminal: false, environment: [:]) == false, "CI or a pipe")
        #expect(Term.canAnswer(interactive: false, ownerTerminal: true, environment: [:]) == false, "--once")
    }

    /// Where rvd takes a decline without the owner (macOS), `d` asks for
    /// the owner check first: a refused check declines nothing.
    @Test func dWithoutTheOwnersCheckDeclinesNothing() async throws {
        let fixture = try await Self.filed(approve: true)
        var outcome: TermAnswerRun.Outcome?
        _ = try await Self.run(fixture, ownerAuth: .cancelled) {
            outcome = await TermAnswerRun.perform(Self.decline, declineChecksOwner: true)
        }
        #expect(outcome == TermAnswerRun.Outcome(ok: false, line: "p-1 was not declined; nothing changed"))
        let (state, _) = Self.state(fixture)
        #expect(state.waiting.map(\.id) == ["proposal:p-1"], "still waiting for the owner")
        let none = try await Self.run(fixture, ownerAuth: nil) {
            outcome = await TermAnswerRun.perform(Self.decline, declineChecksOwner: true)
        }
        #expect(outcome?.ok == false)
        #expect(none.stdout.isEmpty)
        #expect(Self.state(fixture).0.waiting.count == 1)
    }

    @Test func dWithTheOwnersCheckDeclines() async throws {
        let fixture = try await Self.filed(approve: true)
        var outcome: TermAnswerRun.Outcome?
        _ = try await Self.run(fixture, ownerAuth: .authenticated) {
            outcome = await TermAnswerRun.perform(Self.decline, declineChecksOwner: true)
        }
        #expect(outcome == TermAnswerRun.Outcome(ok: true, line: "Declined p-1. Nothing changed"))
        #expect(Self.state(fixture).0.waiting.isEmpty)
        #expect(Proposals.allowlist(fixture) == .missing)
    }

    /// Off a terminal `d` refuses before any owner prompt.
    @Test func dOffATerminalNeverPrompts() async throws {
        let fixture = try await Self.filed(approve: true)
        var outcome: TermAnswerRun.Outcome?
        let run = try await Proposals.run(fixture, terminal: false) {
            outcome = await TermAnswerRun.perform(Self.decline, declineChecksOwner: true)
        }
        #expect(outcome?.ok == false)
        #expect(run.stderr.contains("requires an interactive TTY"))
        #expect(Self.state(fixture).0.waiting.count == 1)
    }

    @Test func keysTypedAheadOfAnAnswerAreDropped() {
        var reader = TermKeyReader()
        let before = reader.generation
        reader.pause()
        #expect(reader.isStill == false)
        let parked = reader.parkIfPaused()
        #expect(parked)
        #expect(reader.isStill)
        reader.dropTypedAhead()
        reader.resume()
        #expect(reader.isTypedAhead(before), "a key read before the answer is never replayed")
        #expect(reader.isTypedAhead(reader.generation) == false)
    }

    /// A reader that already hit the end of input never parks: pausing it
    /// must not wait for that.
    @Test func pausingAFinishedReaderDoesNotWait() {
        var reader = TermKeyReader()
        _ = reader.finish()
        reader.pause()
        #expect(reader.isStill)
    }

    /// Two stops under the same rule near the code could be two agents':
    /// the card names neither.
    @Test func anUnlockCardNamesTheAgentOnlyWhenTheStopIsUnique() async throws {
        let home = try isolatedHome()
        let config = RVPolicyPaths.configDirectory(home: home)
        let now = Date()
        let log = DecisionLog(configDirectory: config)
        for (offset, host) in [(-5.0, HookHost.claude), (-3.0, HookHost.codex)] {
            #expect(log.append(DecisionRecord(
                time: now.addingTimeInterval(offset), verdict: .denied, host: .hook(host), tool: .bash,
                command: "git push --force origin main", cwd: "~/code/app", rule: "core.git:push-force-long"), now: now))
        }
        let minted = await AllowOnceStore(baseDirectory: config).mintFromDeny(
            matchingView: MatchingView("git push --force origin main"),
            cwd: try #require(WorkingDirectory(validating: home.rawValue + "/code/app")),
            ruleID: RuleID(rawValue: "core.git:push-force-long"), now: now.addingTimeInterval(-4))
        #expect(minted != nil)
        var sources = TermSources(home: home)
        var state = TermState(now: now, start: .needsYou)
        sources.refresh(&state)
        let ask = try #require(state.waiting.first)
        #expect(ask.kind == "Allow once")
        #expect(ask.agent == "an agent")
    }
}
