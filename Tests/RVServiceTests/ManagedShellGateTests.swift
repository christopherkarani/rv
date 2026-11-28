import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVService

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

    private func evaluate(_ command: String, under state: ManagedPolicyState, home: HomeDirectory) async -> Decision {
        await ManagedGate.$override.withValue(state) {
            let runtime = ServiceRuntime(home: home, allowOnceDirectory: try! isolatedAllowOnceDirectory())
            return await runtime.evaluate(.makeDayOne(command: ShellCommand(rawValue: command))).result.decision
        }
    }

    @Test func anOrganizationDenyStopsWhatThePacksAllow() async throws {
        let homeURL = try isolatedHomeDirectory()
        defer { try? FileManager.default.removeItem(at: homeURL) }
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let command = "git reset --soft HEAD~1"
        let without = await evaluate(command, under: .none, home: home)
        guard case .allow = without else {
            Issue.record("the day-one packs should let \(command) run, got \(without)")
            return
        }
        let with = await evaluate(command, under: try active(Self.noSoftReset), home: home)
        guard case .deny(let deny) = with else {
            Issue.record("an organization shell rule must stop \(command), got \(with)")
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
