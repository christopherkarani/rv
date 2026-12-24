import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVPolicy
import Testing
@testable import RVService

/// `cd x && apply_patch <<'X'`: Codex hands this to the shell, not to its
/// patch tool, so the shell door judges each file the patch names as the
/// file door would.
@Suite("A patch typed in the shell")
struct TypedPatchTests {
    static func patch(_ lines: String...) -> String {
        "apply_patch <<'X'\n*** Begin Patch\n" + lines.joined(separator: "\n") + "\n*** End Patch\nX"
    }

    private func rule(_ command: String, in place: LeanStopsTests.Place, host: HookHost = .codex) async -> String? {
        let result = await WaitingShellStopTests.apply(command, in: place, host: .hook(host))
        return WaitingShellStopTests.rule(result)?.rawValue
    }

    @Test("a patch of the project's own files runs", arguments: [
        patch("*** Update File: README.md", "@@", "-hello", "+bye"),
        patch("*** Add File: src/new.txt", "+run test"),
        "cd src && " + patch("*** Delete File: ../notes.txt"),
        "apply_patch '*** Begin Patch\n*** Update File: README.md\n@@\n-hello\n+bye\n*** End Patch'",
    ])
    func runs(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let result = await WaitingShellStopTests.apply(command, in: place, host: .hook(.codex))
        #expect(result.decision == .allow, "\(command): \(result.decision)")
    }

    @Test("a file the patch tool may not change stops here too", arguments: [
        ("true; " + patch("*** Update File: .env", "@@", "-K=1", "+K=2"), "core.secrets:env"),
        ("cd src && " + patch("*** Add File: a.txt", "+x", "*** Delete File: ../.env"), "core.secrets:env"),
        (patch("*** Update File: README.md", "*** Move to: .env.local"), "core.secrets:env-variant"),
        ("true; " + patch("*** Delete File: ~/.codex/hooks/rv-guard.py"), "core.secrets:rv-wiring"),
        ("true; " + patch("*** Add File: .git/hooks/pre-commit", "+x"), "core.secrets:secrets-scan"),
        ("apply_patch '*** Begin Patch\n*** Update File: .env\n@@\n-K=1\n+K=2\n*** End Patch'", "core.secrets:env"),
    ])
    func stops(command: String, expected: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        for host in [HookHost.codex, .claude] {
            #expect(await rule(command, in: place, host: host) == expected, "\(command) on \(host.rawValue)")
        }
    }

    @Test("what a patch names in text the shell only writes is no change")
    func onlyText() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        #expect(await rule("cat > notes.txt <<'X'\n*** Update File: .env\nX", in: place) == nil)
    }
}
