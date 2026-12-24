import Foundation
import RVDomain
import RVIPC
import RVPolicy
import RVPresentation
import RVTheme
import RVService
import Synchronization
import Testing
@testable import RVCLI
import ArgumentParser
import RVHooks
import RVIsolation

private func withDoctorHome(
    _ body: (URL, OwnedPaths, DoctorEnvironment) throws -> Void
) throws {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-doctor-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try body(
        home,
        OwnedPaths(home: try #require(HomeDirectory(validating: home.path))),
        DoctorEnvironment(
            home: try #require(HomeDirectory(validating: home.path)),
            pathEntries: [],
            fileManager: .default,
            launchAgentLoaded: false
        )
    )
}

private let localReady = ServiceDiagnosticResult.local(
    ServiceFallbackDiagnostic(cause: .down, corePacksReady: true)
)

private func runningDoctorSnapshot(packs: [PackID] = dayOnePackIDs) -> DoctorSnapshotReply {
    DoctorSnapshotReply(
        serviceSemver: "1.0.0",
        state: .running,
        idleExitSeconds: 300,
        packsEnabled: packs,
        checks: [DoctorCheck(id: .packs, status: .ok, message: "ready")]
    )
}

@Test func doctor_hostlessTempHomeIsReadOnlyAndMentionsSetup() throws {
    try withDoctorHome { home, _, environment in
        let before = try FileManager.default.contentsOfDirectory(atPath: home.path)

        let health = ServiceHealth.inspect(
            localReady,
            launchAgentInstalled: false,
            launchAgentLoaded: environment.launchAgentLoaded
        )
        #expect(
            health == .notInstalled(
                .init(corePacksReady: true, serviceSemver: nil, launchAgent: .missing)
            )
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 1)
        #expect(outcome.stdout.contains("not installed"))
        #expect(outcome.stdout.contains("Grok") && outcome.stdout.contains("missing"))
        #expect(outcome.stdout.contains("Pi") && outcome.stdout.contains("missing"))
        #expect(outcome.stdout.contains("OpenCode") && outcome.stdout.contains("missing"))
        #expect(outcome.stdout.contains("Claude") && outcome.stdout.contains("missing"))
        #expect(outcome.stdout.contains(">  rv setup"))
        #expect(outcome.stdout.contains("safety normal"))
        #expect(outcome.stdout.contains("block ledger on"))
        #expect(outcome.stdout.contains("judge  off · opt in with judge.mode"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == before)
    }
}

@Test func doctor_wiredGrokReportsWired() throws {
    try withDoctorHome { home, paths, environment in
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try makeExecutable(home.appendingPathComponent("bin/rv-cli"))
        try FileManager.default.createDirectory(
            atPath: paths.grokDirectory,
            withIntermediateDirectories: true
        )
        let body = try HookHost.grok.adapterResource().rendered(rvPath: executable.path)
        try FileManager.default.createDirectory(
            atPath: (paths.grokHook as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try body.write(toFile: paths.grokHook, atomically: true, encoding: .utf8)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Grok") && outcome.stdout.contains("wired"))
        #expect(outcome.stdout.contains("file-tool"))
        #expect(outcome.stdout.contains(">  rv setup    Wire Grok") == false)
    }
}

@Test func doctor_wiredClaudeReportsWired() throws {
    try withDoctorHome { home, paths, environment in
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try makeExecutable(home.appendingPathComponent("bin/rv-cli"))
        try FileManager.default.createDirectory(
            atPath: paths.claudeDirectory,
            withIntermediateDirectories: true
        )
        let merged = try ClaudeSettingsMerge.merge(
            existingData: nil,
            rvPath: executable.path,
            interpreter: "/usr/bin/python3",
            adapterPath: ClaudeSettingsMerge.adapterPath(settingsPath: paths.claudeSettings),
            force: false
        )
        try merged.data.write(to: URL(fileURLWithPath: paths.claudeSettings))

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Claude") && outcome.stdout.contains("wired"))
        #expect(outcome.stdout.contains("file-tool"))
    }
}

@Test func doctor_wiredAntigravityReportsFileTool() throws {
    try withDoctorHome { home, paths, environment in
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try makeExecutable(home.appendingPathComponent("bin/rv-cli"))
        try FileManager.default.createDirectory(
            atPath: paths.antigravityDirectory,
            withIntermediateDirectories: true
        )
        let merged = try AntigravityHooksMerge.merge(
            existingData: nil,
            rvPath: executable.path,
            interpreter: "/usr/bin/python3",
            adapterPath: AntigravityHooksMerge.adapterPath(hooksPath: paths.antigravityHooksJSON),
            force: false
        )
        try FileManager.default.createDirectory(
            atPath: (paths.antigravityHooksJSON as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try merged.data.write(to: URL(fileURLWithPath: paths.antigravityHooksJSON))

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Antigravity") && outcome.stdout.contains("wired"))
        #expect(outcome.stdout.contains("file-tool"))
        #expect(outcome.stdout.contains("shell-only") == false)
    }
}

@Test func doctor_antigravityShellOnly_reportsBrokenNotOccupied() throws {
    try withDoctorHome { _, paths, environment in
        try FileManager.default.createDirectory(
            atPath: paths.antigravityDirectory,
            withIntermediateDirectories: true
        )
        let shellOnly = """
        {
          "rv-guard": {
            "enabled": true,
            "PreToolUse": [
              {
                "matcher": "run_command",
                "hooks": [
                  { "type": "command", "command": "RV_BINARY=/r python3 /c/hooks/rv-guard.py", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try FileManager.default.createDirectory(
            atPath: (paths.antigravityHooksJSON as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try shellOnly.write(toFile: paths.antigravityHooksJSON, atomically: true, encoding: .utf8)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Antigravity") && outcome.stdout.contains("broken"))
        #expect(try String(contentsOfFile: paths.antigravityHooksJSON, encoding: .utf8) == shellOnly)
    }
}

@Test func doctor_wiredCursorReportsFileTool() throws {
    try withDoctorHome { home, paths, environment in
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try makeExecutable(home.appendingPathComponent("bin/rv-cli"))
        try FileManager.default.createDirectory(
            atPath: (paths.cursorHook as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        let body = try HookHost.cursor.adapterResource().rendered(rvPath: executable.path)
        try body.write(toFile: paths.cursorHook, atomically: true, encoding: .utf8)
        let merged = try CursorHooksMerge.merge(
            existingData: nil,
            interpreter: "/usr/bin/python3",
            adapterPath: paths.cursorHook
        )
        try merged.data.write(to: URL(fileURLWithPath: paths.cursorHooksJSON))

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Cursor") && outcome.stdout.contains("wired"))
        #expect(outcome.stdout.contains("file-tool"))
        #expect(outcome.stdout.contains("shell-only") == false)
    }
}

@Test func doctor_cursorShellOnlyWhenPreToolUseMissing() throws {
    try withDoctorHome { home, paths, environment in
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try makeExecutable(home.appendingPathComponent("bin/rv-cli"))
        try FileManager.default.createDirectory(
            atPath: (paths.cursorHook as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        let body = try HookHost.cursor.adapterResource().rendered(rvPath: executable.path)
        try body.write(toFile: paths.cursorHook, atomically: true, encoding: .utf8)
        let shellOnly = """
        {
          "version": 1,
          "hooks": {
            "beforeShellExecution": [
              { "command": "python3 \(paths.cursorHook)", "failClosed": true, "timeout": 5 }
            ]
          }
        }
        """
        try shellOnly.write(toFile: paths.cursorHooksJSON, atomically: true, encoding: .utf8)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Cursor") && outcome.stdout.contains("wired"))
        #expect(outcome.stdout.contains("shell-only"))
        #expect(outcome.stdout.contains("file-tool") == false)
    }
}

@Test func doctor_claudeStaleLegacyFingerprint_reportsBrokenNotOccupied() throws {
    try withDoctorHome { _, paths, environment in
        try FileManager.default.createDirectory(
            atPath: paths.claudeDirectory,
            withIntermediateDirectories: true
        )
        let stale = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "/old/rv hook --host claude", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try stale.write(toFile: paths.claudeSettings, atomically: true, encoding: .utf8)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Claude") && outcome.stdout.contains("broken"))
        #expect(outcome.stdout.contains("Replace occupied") == false)
        #expect(try String(contentsOfFile: paths.claudeSettings, encoding: .utf8) == stale)
    }
}

@Test func doctor_claudeOccupiedForeignGuard_reportsOccupied() throws {
    try withDoctorHome { _, paths, environment in
        try FileManager.default.createDirectory(
            atPath: paths.claudeDirectory,
            withIntermediateDirectories: true
        )
        let occupied = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "python3 /opt/other/rv-guard.py", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try occupied.write(toFile: paths.claudeSettings, atomically: true, encoding: .utf8)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Claude") && outcome.stdout.contains("occupied"))
        #expect(try String(contentsOfFile: paths.claudeSettings, encoding: .utf8) == occupied)
    }
}

@Test func doctor_claudeMissingBakedRv_reportsBrokenNotWired() throws {
    try withDoctorHome { _, paths, environment in
        try FileManager.default.createDirectory(
            atPath: paths.claudeDirectory,
            withIntermediateDirectories: true
        )
        let merged = try ClaudeSettingsMerge.merge(
            existingData: nil,
            rvPath: "/nonexistent/rv",
            interpreter: "/usr/bin/python3",
            adapterPath: ClaudeSettingsMerge.adapterPath(settingsPath: paths.claudeSettings),
            force: false
        )
        try merged.data.write(to: URL(fileURLWithPath: paths.claudeSettings))

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Claude") && outcome.stdout.contains("broken"))
        #expect(outcome.stdout.contains("wired") == false)
    }
}

@Test func doctor_reachableServiceReportsLaunchAgentLoadedAndCompatibleVersion() throws {
    try withDoctorHome { _, _, initialEnvironment in
        var environment = initialEnvironment
        environment.launchAgentLoaded = true
        let diagnostics = ServiceDiagnosticResult.xpc(
            snapshot: runningDoctorSnapshot(),
            localCorePacksReady: true
        )
        let health = ServiceHealth.inspect(
            diagnostics,
            launchAgentInstalled: false,
            launchAgentLoaded: environment.launchAgentLoaded
        )
        #expect(
            health == .reachable(
                .init(
                    snapshot: runningDoctorSnapshot(),
                    localCorePacksReady: true,
                    launchAgent: .loaded
                )
            )
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: diagnostics,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.stdout.contains("launch-agent loaded"))
        #expect(outcome.stdout.contains("rv.ipc.v1 · api 1.0.0"))
        #expect(outcome.stdout.contains("dev.rv.evaluate"))
    }
}

@Test func doctor_reachableServiceUsesLaunchAgentProbeState() throws {
    try withDoctorHome { _, _, environment in
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(
                snapshot: runningDoctorSnapshot(),
                localCorePacksReady: true
            ),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.stdout.contains("launch-agent missing"))
        #expect(outcome.stdout.contains("launch-agent loaded") == false)
    }
}

@Test func doctor_foreignGrokOwnedFileIsOccupiedAndPreserved() throws {
    try withDoctorHome { _, paths, environment in
        let foreign = "{\"hooks\":[]}\n"
        try FileManager.default.createDirectory(
            atPath: (paths.grokHook as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try foreign.write(toFile: paths.grokHook, atomically: true, encoding: .utf8)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Grok") && outcome.stdout.contains("occupied"))
        #expect(outcome.stdout.contains("rv setup --force"))
        #expect(outcome.stdout.contains(">  rv setup    Wire Grok") == false)
        #expect(try String(contentsOfFile: paths.grokHook, encoding: .utf8) == foreign)
    }
}

@Test func doctor_nonExecutableBakedPathIsBrokenNotWired() throws {
    try withDoctorHome { _, paths, environment in
        try FileManager.default.createDirectory(
            atPath: (paths.grokHook as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        let body = try HookHost.grok.adapterResource().rendered(rvPath: "/nonexistent/rv")
        try body.write(toFile: paths.grokHook, atomically: true, encoding: .utf8)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Grok") && outcome.stdout.contains("broken"))
        #expect(outcome.stdout.contains(">  rv setup"))
        #expect(outcome.stdout.contains("Grok") && outcome.stdout.contains("wired") == false)
    }
}

@Test func doctor_missingRvCliNextToBakedRvIsBrokenNotWired() throws {
    try withDoctorHome { home, paths, environment in
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try FileManager.default.createDirectory(
            atPath: paths.grokDirectory,
            withIntermediateDirectories: true
        )
        let body = try HookHost.grok.adapterResource().rendered(rvPath: executable.path)
        try FileManager.default.createDirectory(
            atPath: (paths.grokHook as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try body.write(toFile: paths.grokHook, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: environment.pathEntries,
            fileManager: environment.fileManager
        )
        #expect(snapshot.state(for: .grok) == .broken)

        let pretty = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .pretty(colorOffPalette)
        )
        let robot = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .robot
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(robot.stdout.utf8)) as? [String: Any]
        )
        let hosts = try #require(object["hosts"] as? [String: String])

        #expect(pretty.stdout.contains("Grok") && pretty.stdout.contains("broken"))
        #expect(pretty.stdout.contains("wired") == false)
        #expect(hosts["grok"] == "broken")
        #expect(hosts["grok"] != "wired")
        #expect(object["grade"] as? String == "hook")
    }
}

@Test func doctor_nonExecutableRvCliNextToBakedRvIsBrokenNotWired() throws {
    try withDoctorHome { home, paths, environment in
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        let cli = home.appendingPathComponent("bin/rv-cli")
        try FileManager.default.createDirectory(
            at: cli.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try "not-exec".write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: cli.path
        )
        try FileManager.default.createDirectory(
            atPath: paths.grokDirectory,
            withIntermediateDirectories: true
        )
        let body = try HookHost.grok.adapterResource().rendered(rvPath: executable.path)
        try FileManager.default.createDirectory(
            atPath: (paths.grokHook as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try body.write(toFile: paths.grokHook, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: environment.pathEntries,
            fileManager: environment.fileManager
        )
        let installation = snapshot.installation(for: .grok)
        #expect(installation.state == .broken)
        guard case .broken(_, let data) = installation else {
            Issue.record("expected inspect .broken")
            return
        }
        #expect(installation.setupPlan(force: false) == .write(existingData: data))

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .pretty(colorOffPalette)
        )
        let robot = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .robot
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(robot.stdout.utf8)) as? [String: Any]
        )
        let hosts = try #require(object["hosts"] as? [String: String])

        #expect(outcome.stdout.contains("Grok") && outcome.stdout.contains("broken"))
        #expect(outcome.stdout.contains("wired") == false)
        #expect(hosts["grok"] == "broken")
        #expect(object["grade"] as? String == "hook")

        let scanHome = try #require(ScanHome(validating: home.path))
        #expect(
            scanSetupNudgeRecommended(
                hosts: [.grok],
                home: scanHome,
                pathEntries: environment.pathEntries,
                fileManager: environment.fileManager
            )
        )
    }
}

@Test func doctor_detectedGrokWithoutOwnedFileIsAbsentFile() throws {
    try withDoctorHome { _, paths, environment in
        try FileManager.default.createDirectory(
            atPath: paths.grokDirectory,
            withIntermediateDirectories: true
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: runningDoctorSnapshot(), localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Grok") && outcome.stdout.contains("absent-file"))
        #expect(outcome.stdout.contains(">  rv setup"))
        #expect(FileManager.default.fileExists(atPath: paths.grokHook) == false)
    }
}

@Test func doctor_missingDayOnePackExitsOne() throws {
    try withDoctorHome { _, _, environment in
        try PacksConfigStore.save(
            PacksConfig(enabled: ["core.filesystem", "system.disk"], disabled: ["core.git"]),
            home: environment.home
        )
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(
                snapshot: runningDoctorSnapshot(),
                localCorePacksReady: true
            ),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 1)
        #expect(outcome.stdout.contains("disabled core.git"))
        #expect(outcome.stdout.contains(">  rv packs enable core.git"))
        #expect(outcome.stdout.contains("missing core.git") == false)
    }
}

@Test func doctor_unreadablePacksConfigReportsBrokenAndExitsOne() throws {
    try withDoctorHome { _, _, environment in
        let url = PacksConfigStore.configURL(home: environment.home)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // Invalid UTF-8: the doors fail closed to every pack; doctor must
        // say the config is broken instead of reporting a healthy registry.
        try Data([0xFF, 0xFE, 0x5B, 0x70]).write(to: url)
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(
                snapshot: runningDoctorSnapshot(),
                localCorePacksReady: true
            ),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 1)
        #expect(outcome.stdout.contains("broken"))
    }
}

@Test func doctor_homePackIDReadFailureDoesNotUseServiceSnapshot() {
    let view = DoctorRun.packsView(
        .unreadable,
        packCheckReady: true
    )

    #expect(view.enabled.isEmpty)
    #expect(view.registry == .broken)
    #expect(view.areDayOnePacksReady == false)
}

@Test func doctor_staleServiceSnapshotDoesNotHideEnabledDayOne() throws {
    try withDoctorHome { _, _, environment in
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(
                snapshot: runningDoctorSnapshot(packs: [.coreGit]),
                localCorePacksReady: true
            ),
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("core.filesystem · core.git · system.disk"))
        #expect(outcome.stdout.contains("disabled core.git") == false)
        #expect(outcome.stdout.contains("missing core.git") == false)
    }
}

@Test func doctor_runningServiceWithUnavailableLocalFallbackExitsOne() throws {
    try withDoctorHome { _, _, environment in
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(
                snapshot: runningDoctorSnapshot(),
                localCorePacksReady: false
            ),
            appearance: .robot
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8)) as? [String: Any]
        )

        #expect(outcome.exitCode == 1)
        #expect(object["ok"] as? Bool == false)
        let service = try #require(object["service"] as? [String: Any])
        #expect(service["local_packs_ready"] as? Bool == false)
    }
}

@Test func doctor_runningServiceWithoutExplicitPackCheckExitsOne() throws {
    try withDoctorHome { _, _, environment in
        let snapshot = DoctorSnapshotReply(
            serviceSemver: "1.0.0",
            state: .running,
            idleExitSeconds: 300,
            packsEnabled: dayOnePackIDs,
            checks: []
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: snapshot, localCorePacksReady: true),
            appearance: .robot
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8)) as? [String: Any]
        )
        let packs = try #require(object["packs"] as? [String: Any])

        #expect(outcome.exitCode == 1)
        #expect(packs["registry"] as? String == "broken")

        let pretty = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: snapshot, localCorePacksReady: true),
            appearance: .pretty(colorOffPalette)
        )
        #expect(pretty.stdout.contains("broken"))
    }
}

@Test func doctor_missingServiceDoesNotInventServiceVersion() throws {
    try withDoctorHome { _, _, environment in
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .robot
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8)) as? [String: Any]
        )
        let service = try #require(object["service"] as? [String: Any])

        #expect(service["service_semver"] == nil)
    }
}

@Test func doctor_configPathThatIsNotDirectoryExitsOne() throws {
    try withDoctorHome { _, paths, environment in
        try FileManager.default.createDirectory(
            atPath: (paths.configDirectory as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "not a directory".write(
            toFile: paths.configDirectory,
            atomically: true,
            encoding: .utf8
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.exitCode == 1)
        #expect(outcome.stdout.contains("unreadable"))
    }
}

@Test func doctor_robotIsOneJSONObjectWithoutCommandOrTerminalChrome() throws {
    try withDoctorHome { _, _, environment in
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(
                snapshot: runningDoctorSnapshot(),
                localCorePacksReady: true
            ),
            appearance: .robot
        )
        let data = Data(outcome.stdout.utf8)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(outcome.stdout.split(separator: "\n").count == 1)
        #expect(object["schema"] as? String == "rv.doctor.v1")
        #expect(object["grade"] as? String == "hook")
        #expect(object["ok"] as? Bool == true)
        #expect(object["command"] == nil)
        #expect(object["argv"] == nil)
        #expect(outcome.stdout.contains("\u{001B}") == false)
        #expect(outcome.stdout.contains("═") == false)
    }
}

@Test func doctor_skewFormatsTheSharedWarning() throws {
    try withDoctorHome { _, _, environment in
        let diagnostics = ServiceDiagnosticResult.local(
            ServiceFallbackDiagnostic(
                cause: .skew(.protocolMismatch),
                corePacksReady: true,
                serviceSemver: "1.0.0"
            )
        )
        let health = ServiceHealth.inspect(
            diagnostics,
            launchAgentInstalled: false,
            launchAgentLoaded: false
        )
        #expect(
            health == .skew(
                reason: .protocolMismatch,
                source: .local(
                    .init(
                        corePacksReady: true,
                        serviceSemver: "1.0.0",
                        launchAgent: .missing
                    )
                )
            )
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: diagnostics,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.stdout.contains("skew"))
        #expect(outcome.stdout.contains("protocol mismatch"))
        #expect(outcome.stdout.contains("running       ") == false)
    }
}

@Test func doctor_requestFailureFormatsAsDownWithSharedWarning() throws {
    try withDoctorHome { _, _, environment in
        let diagnostics = ServiceDiagnosticResult.local(
            ServiceFallbackDiagnostic(
                cause: .requestFailed(.invalidResponse),
                corePacksReady: true,
                serviceSemver: "1.0.0"
            )
        )
        let health = ServiceHealth.inspect(
            diagnostics,
            launchAgentInstalled: false,
            launchAgentLoaded: false
        )
        #expect(
            health == .requestFailed(
                failure: .invalidResponse,
                local: .init(
                    corePacksReady: true,
                    serviceSemver: "1.0.0",
                    launchAgent: .missing
                )
            )
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: diagnostics,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.stdout.contains("down"))
        #expect(outcome.stdout.contains("not installed") == false)
        #expect(outcome.stdout.contains("invalid response"))
    }
}

@Test func doctor_downWithInstalledAgentIsDownNotNotInstalled() throws {
    try withDoctorHome { home, paths, environment in
        try FileManager.default.createDirectory(
            atPath: (paths.evaluateServiceFile as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "plist".write(toFile: paths.evaluateServiceFile, atomically: true, encoding: .utf8)
        let before = try FileManager.default.contentsOfDirectory(atPath: home.path)

        let health = ServiceHealth.inspect(
            localReady,
            launchAgentInstalled: true,
            launchAgentLoaded: false
        )
        #expect(
            health == .down(
                .local(.init(corePacksReady: true, serviceSemver: nil, launchAgent: .installed))
            )
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: localReady,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.stdout.contains("down"))
        #expect(outcome.stdout.contains("not installed") == false)
        #expect(outcome.stdout.contains("launch-agent installed"))
        #expect(try String(contentsOfFile: paths.evaluateServiceFile, encoding: .utf8) == "plist")
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == before)
    }
}

@Test func doctor_unavailableLocalCoreReportsNoEnabledPacks() throws {
    try withDoctorHome { _, _, environment in
        let diagnostics = ServiceDiagnosticResult.local(
            ServiceFallbackDiagnostic(cause: .down, corePacksReady: false)
        )
        let health = ServiceHealth.inspect(
            diagnostics,
            launchAgentInstalled: false,
            launchAgentLoaded: false
        )
        #expect(health.enabledPacks.isEmpty)
        #expect(health.packCheckReady == false)
        #expect(health.fallbackReady == false)

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: diagnostics,
            appearance: .robot
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8)) as? [String: Any]
        )
        let packs = try #require(object["packs"] as? [String: Any])

        #expect(outcome.exitCode == 1)
        #expect(packs["enabled"] as? [String] == dayOnePackIDs.map(\.rawValue))
        #expect(packs["registry"] as? String == "broken")
        #expect(packs["day_one_ready"] as? Bool == false)
    }
}

@Test func doctor_xpcDownSnapshotFormatsAsDownNotNotInstalled() throws {
    try withDoctorHome { _, _, environment in
        let snapshot = DoctorSnapshotReply(
            serviceSemver: "1.0.0",
            state: .down,
            idleExitSeconds: 300,
            packsEnabled: dayOnePackIDs,
            checks: [DoctorCheck(id: .packs, status: .ok, message: "ready")]
        )
        let diagnostics = ServiceDiagnosticResult.xpc(
            snapshot: snapshot,
            localCorePacksReady: true
        )
        let health = ServiceHealth.inspect(
            diagnostics,
            launchAgentInstalled: false,
            launchAgentLoaded: false
        )
        #expect(
            health == .down(
                .xpc(
                    .init(
                        snapshot: snapshot,
                        localCorePacksReady: true,
                        launchAgent: .missing
                    )
                )
            )
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: diagnostics,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.stdout.contains("down"))
        #expect(outcome.stdout.contains("not installed") == false)
        #expect(outcome.stdout.contains("running       ") == false)
    }
}

@Test func doctor_xpcSkewSnapshotFormatsAsSkew() throws {
    try withDoctorHome { _, _, environment in
        let snapshot = DoctorSnapshotReply(
            serviceSemver: "1.0.0",
            state: .skew,
            idleExitSeconds: 300,
            packsEnabled: dayOnePackIDs,
            lastError: "peer supplied detail",
            checks: [DoctorCheck(id: .packs, status: .ok, message: "ready")]
        )
        let diagnostics = ServiceDiagnosticResult.xpc(
            snapshot: snapshot,
            localCorePacksReady: true
        )
        let health = ServiceHealth.inspect(
            diagnostics,
            launchAgentInstalled: false,
            launchAgentLoaded: false
        )
        #expect(
            health == .skew(
                reason: nil,
                source: .xpc(
                    .init(
                        snapshot: snapshot,
                        localCorePacksReady: true,
                        launchAgent: .missing
                    )
                )
            )
        )

        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: diagnostics,
            appearance: .pretty(colorOffPalette)
        )

        #expect(outcome.stdout.contains("skew"))
        #expect(outcome.stdout.contains("running       ") == false)
        #expect(outcome.stdout.contains("service reported an error"))
        #expect(outcome.stdout.contains("peer supplied detail") == false)
    }
}

@Test func doctor_serviceDown_robotOkIsFalseAndExitsOne() throws {
    try withDoctorHome { _, _, environment in
        let snapshot = DoctorSnapshotReply(
            serviceSemver: "1.0.0",
            state: .down,
            idleExitSeconds: 300,
            packsEnabled: dayOnePackIDs,
            checks: [DoctorCheck(id: .packs, status: .ok, message: "ready")]
        )
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .xpc(snapshot: snapshot, localCorePacksReady: true),
            appearance: .robot
        )
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(outcome.stdout.utf8)) as? [String: Any]
        )
        let service = try #require(object["service"] as? [String: Any])
        #expect(service["state"] as? String == "down")
        #expect(service["local_packs_ready"] as? Bool == true)
        #expect(object["ok"] as? Bool == false)
        #expect(outcome.exitCode == 1)
    }
}

@Test func doctor_isRegisteredOnRootCommand() {
    #expect(RV.configuration.subcommands.contains { $0.configuration.commandName == "doctor" })
}

@Test func doctor_live_usesHOME() {
    let home = "/tmp/rv-doctor-live-\(UUID().uuidString)"
    let environment = DoctorEnvironment.live(environment: ["HOME": home, "PATH": "/usr/bin:/bin"])
    #expect(environment?.home.rawValue == home)
    #expect(environment?.pathEntries == ["/usr/bin", "/bin"])
}

@Test func doctor_live_emptyHOME_isNil() {
    #expect(HomeDirectory(validating: "") == nil)
    #expect(DoctorEnvironment.live(environment: ["HOME": ""]) == nil)
    #expect(DoctorEnvironment.live(environment: [:]) == nil)
}

@Test func doctor_reportsInjectedLeftoversWithoutChangingTheExitCode() throws {
    try withDoctorHome { _, _, base in
        var environment = base
        let quiet = DoctorRun.run(environment: environment, diagnostics: localReady, appearance: .pretty(colorOffPalette))
        environment.leftovers = .summary(DoctorLeftoversSummary(sessions: 1, strandedImages: 0, unattachedImageFiles: 2))
        let found = DoctorRun.run(environment: environment, diagnostics: localReady, appearance: .pretty(colorOffPalette))
        let robot = DoctorRun.run(environment: environment, diagnostics: localReady, appearance: .robot)

        #expect(quiet.stdout.contains("Workspaces") == false)
        #expect(found.exitCode == quiet.exitCode)
        #expect(found.stdout.contains("1 unfinished session · 0 stranded images · 2 unattached image files"))
        #expect(found.stdout.contains(">  rv workspace leftovers"))
        #expect(robot.stdout.contains(#""leftovers":{"applicable":true,"sessions":1,"stranded_images":0,"unattached_image_files":2}"#))
    }
}

@Test func doctor_liveLeftoversProbeMatchesThePlatform() {
#if os(macOS)
    guard case .summary = DoctorEnvironment.liveLeftovers(
        probe: .init(sessions: { [] }, disk: { (0, 0, []) }, parked: { [] })) else {
        Issue.record("macOS doctor summarizes leftovers")
        return
    }
#else
    #expect(DoctorEnvironment.liveLeftovers() == .notApplicable)
#endif
}

/// A parked folder reads as a command takes it, with its day when not today.
@Test func doctor_parkedFoldersReadFromHome() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let now = Date(timeIntervalSince1970: 1_797_000_000)
    let july = Date(timeIntervalSince1970: 1_783_987_200)
    let shown = DoctorEnvironment.parked(
        [
            ParkedSavedFolder(path: "/Users/c/.rv-saved-2E52", modified: july),
            ParkedSavedFolder(path: "/Volumes/w/.rv-saved-AB", modified: now),
            ParkedSavedFolder(path: "/Users/c/code/.rv-saved-CD", modified: nil),
        ], home: "/Users/c", now: now, calendar: calendar)
    #expect(shown == [
        DoctorParkedFolder(path: "~/.rv-saved-2E52", since: "14 Jul"),
        DoctorParkedFolder(path: "/Volumes/w/.rv-saved-AB"),
        DoctorParkedFolder(path: "~/code/.rv-saved-CD"),
    ])
}

/// 19 Dec: a folder whose old name rv knows and is free carries the
/// put-back; a taken one shows its old name but stays the person's.
@Test func doctor_parkedFoldersKnowWhereTheyWere() {
    let now = Date(timeIntervalSince1970: 1_797_000_000)
    let shown = DoctorEnvironment.parked(
        [
            ParkedSavedFolder(path: "/Users/c/.rv-saved-2E52", modified: nil, original: "/Users/c/rv_test", originalFree: true),
            ParkedSavedFolder(path: "/Users/c/.rv-saved-AB", modified: nil, original: "/Users/c/site", originalFree: false),
        ], home: "/Users/c", now: now)
    #expect(shown == [
        DoctorParkedFolder(
            path: "~/.rv-saved-2E52", was: "~/rv_test",
            putBack: DoctorPutBack(saved: "/Users/c/.rv-saved-2E52", original: "/Users/c/rv_test")),
        DoctorParkedFolder(path: "~/.rv-saved-AB", was: "~/site"),
    ])
    var model = KeeperPlanTests.model()
    model.leftovers = .summary(DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0, parked: shown))
    let plan = DoctorRepairPlan.plan(model)
    #expect(plan?.oneYes == [.putBackFolders([DoctorPutBack(saved: "/Users/c/.rv-saved-2E52", original: "/Users/c/rv_test")])])
    #expect(plan?.items.last == "Put 1 folder back where it was")
}

@Test func doctor_modeWordUsesTheVocabulary() {
    #expect(DoctorRun.modeWord(.enforce) == CommandVocabulary.PlannedWord.guarding)
    // Watch mode is gone (0.4.0): doctor never says watching.
    #expect(DoctorRun.modeWord(.observe, paused: true) == "paused")
    #expect(DoctorRun.modeWord(.observe) == "not guarding (rv setup fixes it)")
    #expect(DoctorRun.modeWord(.observe).contains(CommandVocabulary.PlannedWord.watching) == false)
}

/// `rv doctor` against a fake rvd that answers at once, so the time is all
/// doctor's own work. Counts the in-process pack compiles (the seconds-long
/// part), and keeps the quickest of up to `runs` runs.
private func doctorWithAHealthyService(runs: Int) async throws -> (stdout: String, best: Duration, compiles: Int) {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-doctor-timing-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let homeDirectory = try #require(HomeDirectory(validating: home.path))
    let sessions = Mutex(0)
    let client = ServiceClient(
        transport: ScriptedTransport(
            ack: HelloAckView(protocolName: ProtocolVersion.name, serviceSemver: ProtocolVersion.serviceSemver, status: .ok),
            responseResult: .doctorSnapshot(runningDoctorSnapshot())
        ),
        lazySession: {
            sessions.withLock { $0 += 1 }
            return EvaluateSession()
        },
        allowOnceDirectory: try isolatedAllowOnceDirectory(),
        home: homeDirectory
    )
    let environment = DoctorEnvironment(
        home: homeDirectory, pathEntries: [], fileManager: .default, launchAgentLoaded: true
    )

    let clock = ContinuousClock()
    var outcome: DoctorOutcome?
    var best = Duration.seconds(3_600)
    for _ in 0..<runs where best >= .seconds(1) {
        let elapsed = await clock.measure {
            outcome = await DoctorRun.collect(
                environment: { environment }, client: client, appearance: .pretty(colorOffPalette)
            )
        }
        best = min(best, elapsed)
    }
    return (try #require(outcome).stdout, best, sessions.withLock { $0 })
}

/// C4: with a healthy rvd, `rv doctor` never compiles the packs itself.
@Test func doctor_healthyServiceCompilesNoPacks() async throws {
    let doctor = try await doctorWithAHealthyService(runs: 1)
    #expect(doctor.compiles == 0)
    #expect(doctor.stdout.contains("running"))
}

/// C4: and it answers in under a second. A wall-clock bound, so it is on
/// `Scripts/ci-timing-tests.txt`. Best of three: a parallel test run can park
/// this task behind other suites' blocking work, which is the harness's
/// time, not doctor's.
@Test func doctor_healthyServiceFinishesUnderASecond() async throws {
    let doctor = try await doctorWithAHealthyService(runs: 3)
    #expect(doctor.best < .seconds(1), "rv doctor took \(doctor.best) with a healthy rvd")
}

/// G6b: a pack id a bundle update dropped (or any line rv skips) is named
/// by file and line, so the owner knows which pack is no longer enforced.
@Test func doctorNamesTheSkippedPacksLine() throws {
    let home = try isolatedHome()
    let url = PacksConfigStore.configURL(home: home)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "[packs]\nenabled = [\n  \"database.redis\",\n  \"database.gone\",\n]\n".write(
        to: url, atomically: true, encoding: .utf8)
    let problems = DoctorRun.packsConfigProblems(home: home)
    #expect(problems.count == 1)
    #expect(problems.first?.id == "packs-config")
    #expect(problems.first?.severity == .warn)
    #expect(problems.first?.summary == "\(url.path):4  [packs] no pack, category or preset is named database.gone; rv skips this line")
    #expect(DoctorRun.packsConfigProblems(home: try isolatedHome()).isEmpty)
}
