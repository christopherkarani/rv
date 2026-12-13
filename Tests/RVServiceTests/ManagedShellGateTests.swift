import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVService
import RVHistory
import RVIPC

/// The signed organization policy's `shell.rules` (F5) reach rvd's shell
/// door: an org deny stops a command the packs let run, and pins enforce.
@Suite("Managed shell rules at the door")
struct ManagedShellGateTests {
    private func active(_ json: String) throws -> ManagedPolicyState {
        let policy = try ManagedPolicy.decode(Data(json.utf8)).get()
        return .active(ManagedPolicyBundle(policy: policy, sha256: "test", isSigned: true, directory: "/etc/rv/managed"))
    }

    private static let noSoftReset =
        #"{"version":1,"shell":{"rules":[{"id":"org.git:no-soft-reset","verdict":"deny","predicate":"gitReset","mode":"soft"}]}}"#

    /// A fresh home; `guardMode` goes into `config.json` (judge left at its
    /// default, shadow).
    private func isolatedHome(guardMode: String?) throws -> HomeDirectory {
        let home = try #require(HomeDirectory(validating: try isolatedHomeDirectory().path))
        if let guardMode {
            let config = RVPolicyPaths.configDirectory(home: home)
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            try #"{"guard":{"mode":"\#(guardMode)"}}"#
                .write(to: config.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        }
        return home
    }

    /// The two shell doors: rvd's evaluate (SDK, `rv test`) and the hook.
    enum Door: CaseIterable, Sendable { case service, hook }

    private func evaluate(
        _ command: String, under state: ManagedPolicyState, home: HomeDirectory, door: Door
    ) async -> Decision {
        await ManagedGate.$override.withValue(state) {
            switch door {
            case .service:
                let runtime = ServiceRuntime(home: home, allowOnceDirectory: try! isolatedAllowOnceDirectory())
                return await runtime.evaluate(.makeDayOne(command: ShellCommand(rawValue: command))).result.decision
            case .hook:
                // As `PolicyCeilingGateTests` drives the hook path.
                return await GatedEvaluate().apply(
                    command: ShellCommand(rawValue: command),
                    cwd: WorkingDirectory(validating: home.rawValue),
                    home: home,
                    grants: EphemeralAllowOnceTable(),
                    now: Date(timeIntervalSince1970: 1_800_000_000),
                    allowlist: { .empty },
                    host: .hook(.claude)
                ).decision
            }
        }
    }

    @Test(arguments: Door.allCases)
    func anOrganizationDenyStopsWhatThePacksAllow(door: Door) async throws {
        let home = try isolatedHome(guardMode: nil)
        defer { remove(home) }
        let command = "git reset --soft HEAD~1"
        let without = await evaluate(command, under: .none, home: home, door: door)
        guard case .allow = without else {
            Issue.record("the day-one packs should let \(command) run, got \(without)")
            return
        }
        let with = await evaluate(command, under: try active(Self.noSoftReset), home: home, door: door)
        guard case .deny(let deny) = with else {
            Issue.record("an organization shell rule must stop \(command), got \(with)")
            return
        }
        #expect(deny.ruleID.rawValue == "org.git:no-soft-reset", "\(deny.ruleID.rawValue)")
    }

    /// Observe mode in `config.json` is a same-user switch: with org rules
    /// the gate pins enforce, so the hook still stops the command.
    @Test func observeModeDoesNotTurnAnOrganizationRuleIntoAWarning() async throws {
        let home = try isolatedHome(guardMode: "observe")
        defer { remove(home) }
        let with = await evaluate("git reset --soft HEAD~1", under: try active(Self.noSoftReset), home: home, door: .hook)
        guard case .deny(let deny) = with else {
            Issue.record("observe must not drop an organization shell rule, got \(with)")
            return
        }
        #expect(deny.ruleID.rawValue == "org.git:no-soft-reset")
    }

    @Test func shellRulesPinEnforceAndSurviveOnlyFromASignedPolicy() throws {
        let state = try active(Self.noSoftReset)
        ManagedGate.$override.withValue(state) {
            #expect(ManagedGate.pinsEnforce(home: nil))
            #expect(ManagedGate.requiredShellRules(home: nil).map(\.id.rawValue) == ["org.git:no-soft-reset"])
        }
        ManagedGate.$override.withValue(ManagedPolicyState.none) {
            #expect(ManagedGate.requiredShellRules(home: nil).isEmpty)
        }
        ManagedGate.$override.withValue(.invalid("bad signature")) {
            #expect(ManagedGate.requiredShellRules(home: nil).isEmpty)
        }
    }
}
