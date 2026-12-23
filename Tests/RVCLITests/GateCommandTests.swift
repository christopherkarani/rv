import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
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
                    guard approves else { throw Stop("declined", needsOwner: true, exit: 77) }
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
        await #expect(throws: Stop("declined", needsOwner: true, exit: 77)) {
            try await desk.runner(approves: false).run(command, in: world)
        }
        #expect(desk.calls == ["ask set safety to strict · -"])
        #expect(try safety(world).loadMachine() == .normal)
        #expect(try changes(world).isEmpty)
    }

    /// Off a terminal, and with `--propose` on one, a loosening is filed.
    @Test(arguments: [(["normal"], false), (["normal", "--propose"], true)])
    func aLooseningNobodyCanApproveNowIsFiled(arguments: [String], terminal: Bool) async throws {
        let world = try world(terminal: terminal)
        try safety(world).saveMachine(.strict)
        let desk = Desk()
        try await desk.runner().run(try Safety.parse(arguments), in: world)
        #expect(desk.calls == ["propose \(PolicyLoosen.safetyNormal)", "say filed\n"])
        #expect(try safety(world).loadMachine() == .strict)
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
            why: ["run the command yourself in a terminal"], needsOwner: true, exit: OwnerConfirmation.refusalExitCode)) {
                try await desk.runner().run(Mislabelled(), in: world)
            }
        #expect(desk.calls.isEmpty)
        #expect(try safety(world).loadMachine() == .strict)
    }

    // MARK: how a stop ends

    /// Every stop is one JSON line under an agent and the one look's error
    /// for a person, with the same exit code.
    @Test func aStopIsJSONForAnAgentAndInkForAPerson() async throws {
        let home = try isolatedHome()
        for (environment, expected) in [
            (["CLAUDECODE": "1"], #"{"status":"error","reason":"failed","message":"Expected normal or strict.","exit":1}"# + "\n"),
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
            needsOwner: true, exit: 77)
        #expect(stop.agentLine == #"{"status":"error","reason":"needs_owner","message":"Could not do it.","#
            + #""why":["The file is \"locked\"."],"next":{"command":"rv doctor","needs_you":true},"exit":77}"# + "\n")
        #expect(Stop.usage("reason required").agentLine
            == #"{"status":"error","reason":"usage","message":"Reason required.","exit":64}"# + "\n")
    }
}
