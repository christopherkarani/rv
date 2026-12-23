import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVPolicy
import Testing
@testable import RVService

/// An agent that can type into a program it started runs what it types in a
/// shell without rv being asked: opening that shell is what stops.
@Suite("Opening a shell to type into")
struct WaitingShellStopTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)

    static func apply(
        _ command: String, in place: LeanStopsTests.Place, home: HomeDirectory? = nil, host: LedgerHost
    ) async -> EvaluationResult {
        await AgentPromptContext.$current.withValue(AgentPrompt.none) {
            await GatedEvaluate().apply(
                command: ShellCommand(rawValue: command), cwd: place.cwd, home: home ?? place.lean,
                grants: EphemeralAllowOnceTable(), now: now, allowlist: { .empty }, host: host)
        }
    }

    static func rule(_ result: EvaluationResult) -> RuleID? {
        guard case .deny(let deny) = result.decision else { return nil }
        return deny.ruleID
    }

    @Test("it stops on an agent that types into programs, in either stop list", arguments: [
        "bash", "cd /tmp && zsh -l", "sudo -i", "ssh host",
    ])
    func stops(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        for home in [place.lean, place.full] {
            for host in [HookHost.codex, .hermes, .openclaw] {
                let result = await Self.apply(command, in: place, home: home, host: .hook(host))
                #expect(Self.rule(result) == BuiltinRule.waitingShell.ruleID, "\(command) on \(host.rawValue)")
            }
        }
    }

    @Test("an agent with no way to type, and a person, open one as before", arguments: [
        LedgerHost.hook(.claude), .hook(.pi), .hook(.opencode), .tty,
    ])
    func runs(host: LedgerHost) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        #expect(await Self.apply("bash", in: place, host: host).decision == .allow)
    }

    @Test("no cut of another stop on the line lets it through", arguments: [
        "echo x > ~/notes.log; bash", "cp notes.txt ~/Documents/x && bash", "rm -rf build && ssh host",
    ])
    func besideACutStop(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        #expect(await Self.apply(command, in: place, host: .hook(.codex)).decision != .allow, "\(command)")
        #expect(await Self.apply(command, in: place, host: .hook(.claude)).decision == .allow, "\(command)")
    }

    @Test("a package script that opens one stops too")
    func packageScript() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        try #"{"scripts": {"shell": "bash", "list": "ls"}}"#
            .write(to: place.repo.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        #expect(Self.rule(await Self.apply("npm run shell", in: place, host: .hook(.codex))) == BuiltinRule.waitingShell.ruleID)
        #expect(await Self.apply("npm run shell", in: place, host: .hook(.claude)).decision == .allow)
        #expect(await Self.apply("npm run list", in: place, host: .hook(.codex)).decision == .allow)
    }
}
