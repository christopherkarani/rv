import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy
@testable import RVCLI
import ArgumentParser

private struct ObserveAuthRefused: Error {}

/// Records whether the owner check ran; `allow` decides its outcome.
private final class ObserveAuthProbe: @unchecked Sendable {
    // Test double: written by the one setup run under test, read after it.
    private(set) var calls = 0
    let allow: Bool

    init(allow: Bool) {
        self.allow = allow
    }

    func authenticate() async throws {
        calls += 1
        if allow == false { throw ObserveAuthRefused() }
    }
}

/// Watch mode is gone (0.4.0, one posture). `rv setup --observe` still
/// parses (old scripts, install.sh's `RV_INSTALL_MODE=observe`), installs
/// in the one posture and says so. Setup moves an owner's stored watch mode
/// (`guard.mode: observe`, `guard.hosts.<host>: observe`) to it, recorded
/// in the audit trail; an organization gate's config and a config rv cannot
/// read are left as they are.
struct SetupObserveTests {
    @Test func flagStillParses() throws {
        #expect(try Setup.parse(["--observe"]).observe)
        #expect(try Setup.parse([]).observe == false)
    }

    @Test func observeFlag_installsInTheOnePosture_andSaysWatchModeIsGone() async throws {
        try await withObserveHome { home, layout, environment in
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            let probe = ObserveAuthProbe(allow: false)
            let outcome = await observeSetup(environment, probe: probe)
            #expect(outcome.exitCode == 0)
            #expect(probe.calls == 0, "nothing loosens, so no owner check")
            #expect(try guardMode(home) == nil)
            #expect(FileManager.default.fileExists(atPath: layout.grokHook))
            #expect(outcome.stderr.contains("rv setup: Watch mode is gone. rv now stops only what can't be taken back.\n"))
            #expect(outcome.stderr.contains("fix: To loosen rv for a while: rv pause 10m, 30m or 1h\n"))
        }
    }

    @Test func storedWatchMode_movesToTheOnePosture_keepingEachAgentAndEveryOtherKey() async throws {
        try await withObserveHome { home, layout, environment in
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            try writeConfig(home, #"{"analytics.enabled":false,"guard":{"mode":"observe","hosts":{"claude":"observe","cursor":"off","codex":"block"}}}"#)
            let outcome = await plainSetup(environment)
            #expect(outcome.exitCode == 0)
            let root = try config(home)
            #expect(root["analytics.enabled"] as? Bool == false)
            let guardObject = try #require(root["guard"] as? [String: Any])
            #expect(guardObject["mode"] == nil)
            #expect(guardObject["hosts"] as? [String: String] == ["claude": "observe", "cursor": "off", "codex": "block"])
            #expect(outcome.stderr.contains("Watch mode is gone."))
            // Each removal is on the audit trail as a tightening.
            let events = AuditLedger(configDirectory: configURL(home).deletingLastPathComponent())
                .events(AuditFilter(kinds: ["config"]))
            #expect(Set(events.map(\.subject)) == ["guard.mode"])
            #expect(events.allSatisfy { $0.detail["direction"] == "tightening" && $0.detail["prior"] == "observe" })
            // Said once: the next setup finds nothing to move.
            let again = await plainSetup(environment)
            #expect(again.stderr.contains("Watch mode is gone") == false)
        }
    }

    @Test func flatGuardModeObserve_movesToo() async throws {
        try await withObserveHome { home, _, environment in
            try writeConfig(home, #"{"guard.mode":"observe"}"#)
            let outcome = await plainSetup(environment)
            #expect(outcome.exitCode == 0)
            #expect(try config(home)["guard.mode"] == nil)
            #expect(outcome.stderr.contains("Watch mode is gone."))
        }
    }

    @Test func organizationGate_leavesTheTeamsWatchModeAlone() async throws {
        try await withObserveHome { home, _, base in
            var environment = base
            environment.managedEnforce = { _ in true }
            let text = #"{"guard":{"mode":"observe","hosts":{"claude":"observe"}}}"#
            try writeConfig(home, text)
            let outcome = await plainSetup(environment)
            #expect(try String(contentsOf: configURL(home), encoding: .utf8) == text)
            #expect(outcome.stderr.contains("Watch mode is gone") == false)
        }
    }

    /// A non-object `guard`, or duplicate `guard` keys (rvd reads those as
    /// enforce; a rewrite would keep one copy), is never rewritten.
    @Test(arguments: [
        #"{"guard":"loud"}"#,
        #"{"guard":{"mode":"enforce"},"guard":{"mode":"observe"}}"#,
    ])
    func unreadableConfig_isLeftAlone(config: String) async throws {
        try await withObserveHome { home, _, environment in
            try writeConfig(home, config)
            let outcome = await plainSetup(environment)
            #expect(try String(contentsOf: configURL(home), encoding: .utf8) == config)
            #expect(outcome.stderr.contains("Watch mode is gone") == false)
        }
    }

    @Test func plainSetup_neverWritesGuardMode() async throws {
        try await withObserveHome { home, layout, environment in
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            let outcome = await plainSetup(environment)
            #expect(outcome.exitCode == 0)
            #expect(try guardMode(home) == nil)
            #expect(outcome.stderr.contains("Watch mode is gone") == false)
        }
    }

    // MARK: - Helpers

    private func plainSetup(_ environment: SetupEnvironment) async -> SetupOutcome {
        await SetupFlow(makeEnvironment: { environment })
            .run(SetupIntent(kind: .install), authenticate: ObserveAuthProbe(allow: false).authenticate)
    }

    private func observeSetup(_ environment: SetupEnvironment, probe: ObserveAuthProbe) async -> SetupOutcome {
        await SetupFlow(makeEnvironment: { environment })
            .run(SetupIntent(kind: .install, observe: true), authenticate: probe.authenticate)
    }

    private func configURL(_ home: URL) -> URL {
        home.appendingPathComponent(".config/rv/config.json")
    }

    private func writeConfig(_ home: URL, _ text: String) throws {
        try FileManager.default.createDirectory(
            at: configURL(home).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: configURL(home))
    }

    private func config(_ home: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: configURL(home))) as? [String: Any])
    }

    private func guardMode(_ home: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: configURL(home).path) else { return nil }
        return (try config(home)["guard"] as? [String: Any])?["mode"] as? String
    }

    private func withObserveHome(
        _ body: (URL, OwnedPaths, SetupEnvironment) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-setup-observe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dummyRvd = root.appendingPathComponent("rvd")
        try "#!/bin/sh\n".write(to: dummyRvd, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dummyRvd.path)
        let layout = OwnedPaths(home: try #require(HomeDirectory(validating: root.path)))
        var environment = env(home: root, launchctl: RecordingLaunchctl(), rvPath: try observeInstalledRv(in: root))
        environment.managedEnforce = { _ in false }
        try await body(root, layout, environment)
    }
}

/// Doctor-grade `wired` needs an executable baked `rv` with `rv-cli` beside it.
private func observeInstalledRv(in home: URL) throws -> String {
    let bin = home.appendingPathComponent("bin", isDirectory: true)
    try makeExecutable(bin.appendingPathComponent("rv"))
    try makeExecutable(bin.appendingPathComponent("rv-cli"))
    return bin.appendingPathComponent("rv").path
}
