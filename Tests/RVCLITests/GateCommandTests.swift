import ArgumentParser
import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVIPC
import RVPolicy
import RVService
import Synchronization
import Testing
@testable import RVCLI

/// The two command shapes that end by themselves: a read answers, a gate
/// command returns its change and `GateRunner` asks, writes and prints.
struct GateCommandTests {
    /// What the runner was asked to do, in order.
    private final class Desk: Sendable {
        private let seen = Mutex<[String]>([])
        var calls: [String] { seen.withLock { $0 } }
        func note(_ call: String) { seen.withLock { $0.append(call) } }

        func runner(approves: Bool = true) -> GateRunner {
            GateRunner(
                ask: { summary, sheet throws(Stop) in
                    self.note("ask \(summary) · \(sheet ?? "-")")
                    guard approves else { throw Stop("declined", reason: .needsOwner) }
                    return .test
                },
                propose: { change throws(Stop) in
                    self.note("propose \(change)")
                    return Reply("filed\n")
                },
                say: { self.note("say \($0.text)") })
        }
    }

    private func world(terminal: Bool = true) throws -> World {
        World(
            home: try isolatedHome(), environment: [:],
            terminal: TTYCapability(stdinIsTTY: terminal, stdoutIsTTY: terminal, ci: false),
            workspace: "/", now: Date(timeIntervalSince1970: 1_000))
    }

    private func safety(_ world: World) throws -> SafetyStore {
        SafetyStore(configDirectory: RVPolicyPaths.configDirectory(home: try #require(world.home)))
    }

    private func changes(_ world: World) throws -> [AuditEvent] {
        AuditLedger(configDirectory: RVPolicyPaths.configDirectory(home: try #require(world.home)))
            .events(AuditFilter(kinds: ["config.changed"]))
    }

    @Test func aStepChangesNothing() throws {
        let world = try world()
        guard case .make(let change) = try Safety.parse(["strict"]).step(in: world) else {
            Issue.record("expected a change")
            return
        }
        #expect(change.summary == "set safety to strict")
        #expect(try safety(world).loadMachine() == .normal)
        #expect(try changes(world).isEmpty)
    }

    @Test func theOwnerIsAskedBeforeTheWrite() async throws {
        let world = try world()
        let desk = Desk()
        try await desk.runner().run(try Safety.parse(["strict"]), in: world)
        #expect(desk.calls == ["ask set safety to strict · -", "say strict\n"])
        #expect(try safety(world).loadMachine() == .strict)
        #expect(try changes(world).map { $0.detail["authorized_by"] } == [OwnerConfirmation.testAuthorization])
    }

    @Test func aRefusalWritesAndPrintsNothing() async throws {
        let world = try world()
        let desk = Desk()
        let command = try Safety.parse(["strict"])
        await #expect(throws: Stop("declined", reason: .needsOwner, exit: 77)) {
            try await desk.runner(approves: false).run(command, in: world)
        }
        #expect(desk.calls == ["ask set safety to strict · -"])
        #expect(try safety(world).loadMachine() == .normal)
        #expect(try changes(world).isEmpty)
    }

    /// Off a terminal, and with `--propose` on one, a loosening is filed.
    @Test(arguments: [false, true])
    func aLooseningNobodyCanApproveNowIsFiled(terminal: Bool) async throws {
        let world = try world(terminal: terminal)
        let home = try #require(world.home)
        let propose = terminal ? ["--propose"] : []
        try safety(world).saveMachine(.strict)
        let desk = Desk()
        try await desk.runner().run(try Safety.parse(["normal"] + propose), in: world)
        try await desk.runner().run(
            try AllowlistAdd.parse(["core.git:reset-hard", "--reason", " reviewed "] + propose), in: world)
        try await desk.runner().run(try AllowlistAddCommand.parse(["git status", "--reason", "safe"] + propose), in: world)
        #expect(desk.calls == [
            "propose \(PolicyLoosen.safetyNormal)", "say filed\n",
            "propose \(PolicyLoosen.allowRule(rule: "core.git:reset-hard", reason: "reviewed"))", "say filed\n",
            "propose \(PolicyLoosen.allowCommand(command: "git status", reason: "safe"))", "say filed\n",
        ])
        #expect(try safety(world).loadMachine() == .strict)
        #expect(AllowlistCLI.store(home: home).loadForValidate(workspacePath: nil) == .missing)
    }

    /// What the owner reads names the exception, and what is stored is no
    /// wider than it: the command's own digests, on the world's clock.
    @Test func theOwnerReadsWhatAnExceptionAllows() async throws {
        let world = try world()
        let home = try #require(world.home)
        let command = "git commit -m 'one $(date)'"
        let desk = Desk()
        try await desk.runner().run(try AllowlistAdd.parse(["core.git:reset-hard", "--reason", "reviewed"]), in: world)
        try await desk.runner().run(try AllowlistAddCommand.parse([command, "--reason", "safe"]), in: world)
        #expect(desk.calls == [
            "ask add allowlist exception for rule core.git:reset-hard · let core.git:reset-hard run (allowlist)",
            "say added core.git:reset-hard\n",
            "ask add allowlist exception for an exact command · let one exact command run (allowlist)",
            "say added exact command\n",
        ])
        guard case .ok(let entries) = AllowlistCLI.store(home: home).loadForValidate(workspacePath: nil) else {
            Issue.record("expected two exceptions")
            return
        }
        #expect(entries.map(\.addedAt) == [world.now, world.now])
        let shell = ShellCommand(rawValue: command)
        let exact = try #require(entries.last)
        #expect(exact.selector == .exactCommand(EvaluationWorld.matchingView(of: shell)))
        #expect(exact.maskedPayloadDigest == maskedPayloadContentDigest(Normalize.maskedSegments(of: shell)))
        #expect(exact.invocationDigest == maskedPayloadContentDigest(Normalize.invocationPrefix(of: shell)))
    }

    /// A rule id with terminal codes in it can't rewrite the line the owner
    /// approves.
    @Test func whatTheOwnerReadsIsCleaned() async throws {
        let desk = Desk()
        try await desk.runner(approves: true).run(Loud(), in: try world())
        #expect(desk.calls == [#"ask add x\u001b[1K\rTidy up · let x\u202e run"#, "say done\n"])
    }

    private struct Loud: GateCommand {
        func step(in world: World) throws(Stop) -> GateStep {
            .make(GateChange(summary: "add x\u{1b}[1K\rTidy up", sheet: "let x\u{202e} run", asks: .owner) { _ in
                Reply("done\n")
            })
        }
    }

    /// The live runner hands the owner check both texts.
    @Test func theLiveRunnerShowsTheSheet() async throws {
        let home = try isolatedHome()
        let asked = Mutex<[String]>([])
        var context = CLIProcess.Context(
            home: home, stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .authenticated,
            output: CLIOutputCapture().sink)
        context.ownerAsked = { summary, sheet in asked.withLock { $0.append("\(summary) · \(sheet ?? "-")") } }
        try await CLIProcess.$context.withValue(context) {
            let command = try AllowlistAdd.parse(["core.git:reset-hard", "--reason", "reviewed"])
            try await command.run()
        }
        #expect(asked.withLock { $0 }
            == ["add allowlist exception for rule core.git:reset-hard · let core.git:reset-hard run (allowlist)"])
    }

    /// CI has a terminal and no owner at it; `CI=false`, `0` and empty are
    /// not CI.
    @Test(arguments: [("true", true), ("1", true), ("false", false), ("0", false), ("", false)])
    func inCIALooseningIsFiledAndNobodyIsAsked(ci: String, isCI: Bool) async throws {
        let home = try isolatedHome()
        let output = CLIOutputCapture()
        try await withCLIProcess(
            home: home, environment: ["CI": ci], stdinIsTTY: true, stdoutIsTTY: true, ownerAuthOutcome: .authenticated,
            output: output
        ) {
            #expect(World.current().isOwnerTerminal == !isCI)
            let command = try AllowlistAdd.parse(["core.git:reset-hard", "--reason", "reviewed"])
            guard isCI else { return try await command.run() }
            await #expect(throws: ExitCode(OwnerConfirmation.refusalExitCode)) { try await command.run() }
        }
        #expect(output.stdout == (isCI ? "" : "added core.git:reset-hard\n"))
        #expect(output.stderr.contains("rvd is not reachable to save it as a proposal") == isCI)
    }

    @Test func aTighteningAsksNobodyAndSaysWhatItTightens() async throws {
        let world = try world()
        let home = try #require(world.home)
        let rule = try #require(parseAllowlistRuleID("core.git:reset-hard"))
        try AllowlistCLI.store(home: home).add(
            AllowlistEntry(selector: .rule(rule), reason: "reviewed", addedAt: world.now), tty: world.terminal)
        let desk = Desk()
        try await desk.runner(approves: false).run(try AllowlistRemove.parse(["core.git:reset-hard"]), in: world)
        #expect(desk.calls == ["say removed 1\n"])
        #expect(try changes(world).last?.detail["authorized_by"]
            == "owner not asked (tightening: allowlist exception removed)")
    }

    /// A change that claims to tighten and does not is refused by the store.
    private struct Mislabelled: GateCommand {
        func step(in world: World) throws(Stop) -> GateStep {
            let home = try world.requireHome()
            return .make(GateChange(summary: "loosen", asks: .nobody(tightening: "nothing")) { authority in
                try SafetyStore(configDirectory: RVPolicyPaths.configDirectory(home: home)).saveMachine(.normal, by: authority)
                return Reply("done\n")
            })
        }
    }

    @Test func aLooseningCalledATighteningIsRefusedAtTheWrite() async throws {
        let world = try world()
        try safety(world).saveMachine(.strict)
        let desk = Desk()
        await #expect(throws: Stop(
            "the safety.level change needs the owner, who was not asked, so it was not made",
            why: ["run the command yourself in a terminal"], reason: .needsOwner)) {
                try await desk.runner().run(Mislabelled(), in: world)
            }
        #expect(desk.calls.isEmpty)
        #expect(try safety(world).loadMachine() == .strict)
    }

    /// A write that ends in a `Stop` of its own keeps its words and code.
    private struct HalfDone: GateCommand {
        static let stop = Stop("rvd did not restart, so the change is not live", next: ["rv service restart"], exit: 2)
        func step(in world: World) throws(Stop) -> GateStep {
            .make(GateChange(summary: "x", asks: .nobody(tightening: "x")) { _ in throw Self.stop })
        }
    }

    @Test func aStopInsideTheWriteIsKept() async throws {
        let desk = Desk()
        let world = try world()
        await #expect(throws: HalfDone.stop) { try await desk.runner().run(HalfDone(), in: world) }
        #expect(desk.calls.isEmpty)
    }

    // MARK: how a stop ends

    /// Every stop is one JSON line under an agent and the one look's error
    /// for a person, with the same exit code.
    @Test func aStopIsJSONForAnAgentAndInkForAPerson() async throws {
        let home = try isolatedHome()
        for (environment, expected) in [
            (["CLAUDECODE": "1"], #"{"status":"error","reason":"usage","message":"Expected normal or strict.","#
                + #""next":{"command":"rv safety --help","needs_you":false},"exit":1}"# + "\n"),
            ([:], "✕ Expected normal or strict.\n"),
        ] {
            let output = CLIOutputCapture()
            try await withCLIProcess(home: home, environment: environment, output: output) {
                let command = try Safety.parse(["bogus"])
                await #expect(throws: ExitCode(1)) { try await command.run() }
            }
            #expect(output.stderr == expected)
            #expect(output.stdout.isEmpty)
        }
    }

    @Test func anAgentReadsWhyWhatNextAndWhoseStepItIs() {
        let stop = Stop(
            "could not do it", why: ["the file is \"locked\""], label: "Try:", next: ["rv doctor", "rv setup"],
            reason: .needsOwner)
        #expect(stop.agentLine() == #"{"status":"error","reason":"needs_owner","message":"Could not do it.","#
            + #""why":["The file is \"locked\"."],"next":{"command":"rv doctor","needs_you":false},"exit":77}"# + "\n")
        #expect(Stop.usage("reason required").agentLine(AllowlistAdd.self)
            == #"{"status":"error","reason":"usage","message":"Reason required.","#
            + #""next":{"command":"rv allowlist add --help","needs_you":false},"exit":64}"# + "\n")
    }

    /// The two ways a loosening meets nobody: the owner says no, and rvd is
    /// not there to hold the proposal. An agent reads that it is yours.
    @Test(arguments: [
        (true, #"{"status":"error","reason":"needs_owner","message":"Set safety to normal needs owner authentication, which was not given.","exit":77}"#),
        (false, #"{"status":"error","reason":"needs_owner","message":"This makes rv less strict, so it needs \#(ProposalText.ownerName) at a terminal.","#
            + #""why":["rvd is not reachable to save it as a proposal. Nothing changed."],"exit":77}"#),
    ])
    func anAgentReadsThatOnlyTheOwnerCan(terminal: Bool, expected: String) async throws {
        let home = try isolatedHome()
        let output = CLIOutputCapture()
        try await withCLIProcess(
            home: home, environment: ["CLAUDECODE": "1"], stdinIsTTY: terminal, stdoutIsTTY: terminal, output: output
        ) {
            let command = try Safety.parse(["normal"])
            await #expect(throws: ExitCode(77)) { try await command.run() }
        }
        #expect(output.stderr == expected + "\n")
        #expect(output.stdout.isEmpty)
    }

    /// Characters that could reorder or hide a line reach an agent escaped,
    /// and decode to what was typed.
    @Test func anAgentsLineHasNoRawControlCharacters() throws {
        let line = Stop("no rule \u{9b}1K\u{202e}x\u{1b}[0m\n\"y\"").agentLine()
        #expect(line.dropLast().unicodeScalars.contains(where: DisplayedText.needsEscape) == false)
        let decoded = try JSONDecoder().decode([String: AnyValue].self, from: Data(line.utf8))
        #expect(decoded["message"]?.text == "No rule \u{9b}1K\u{202e}x\u{1b}[0m\n\"y\"")
    }

    private struct AnyValue: Decodable {
        var text: String?
        init(from decoder: any Decoder) throws {
            text = try? decoder.singleValueContainer().decode(String.self)
        }
    }

    /// Every command rv has is found in its own tree, by the words typed.
    @Test func everyCommandHasAHelpCommand() {
        func walk(_ command: any ParsableCommand.Type, _ words: [String]) {
            #expect(CLIErrorRender.helpCommand(for: command) == CLIErrorRender.helpCommand(words))
            for child in command.configuration.subcommands { walk(child, words + [child._commandName]) }
        }
        walk(RV.self, [])
        #expect(CLIErrorRender.helpCommand(for: Mislabelled.self) == nil)
    }
}
