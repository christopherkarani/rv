import Foundation
import Testing
import RVAnalytics
import RVDomain
import RVHooks
import RVPolicy
import RVPresentation
@testable import RVCLI

final class FailingLaunchctl: LaunchctlApplying {
    func bootstrap(domain _: String, plist _: URL) throws {
        throw LaunchctlError.nonZeroExit(1)
    }

    func bootout(domain _: String, label _: String) throws {
        throw LaunchctlError.nonZeroExit(1)
    }
}

func withTempHome(_ body: (URL, OwnedPaths, RecordingLaunchctl) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-setup-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let dummyRvd = root.appendingPathComponent("rvd")
    try "#!/bin/sh\n".write(to: dummyRvd, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dummyRvd.path)
    let launchctl = RecordingLaunchctl()
    try body(root, OwnedPaths(home: try #require(HomeDirectory(validating: root.path))), launchctl)
}

func testHomeDirectory(_ path: String) -> HomeDirectory {
    if let home = HomeDirectory(validating: path) {
        return home
    }
    preconditionFailure("test HomeDirectory requires a non-empty path")
}

func env(
    home: URL,
    launchctl: any LaunchctlApplying,
    pathEntries: [String] = [],
    rvPath: String = "/tmp/rv-bin/rv",
    rvdPath: String? = nil,
    touchLaunchd: Bool = true,
    systemctl: any SystemctlApplying = SilentSystemctl(),
    touchSystemd: Bool = false,
    supervisor: EvaluateSupervisor = .launchd,
    installAnalytics: any InstallAnalyticsCapturing = SilentInstallAnalytics()
) -> SetupEnvironment {
    var environment = SetupEnvironment(
        home: testHomeDirectory(home.path),
        pathEntries: pathEntries,
        rvPath: rvPath,
        rvdPath: rvdPath ?? home.appendingPathComponent("rvd").path,
        fileManager: .default,
        launchctl: launchctl,
        systemctl: systemctl,
        touchLaunchd: touchLaunchd,
        touchSystemd: touchSystemd,
        supervisor: supervisor,
        installAnalytics: installAnalytics
    )
    environment.sleep = { _ in }
    return environment
}

/// What a rendered hook command starts with before its interpreter:
/// `/usr/bin/env ` on macOS (`AdapterCommand`), nothing elsewhere.
let adapterLauncher = AdapterCommand.launchesThroughEnv ? AdapterCommand.envLauncher + " " : ""

/// Claude's hook command, spelled out: rv first, Python only when rv has
/// something to say or did not run.
func claudeHookCommandText(rv: String, interpreter: String = "/usr/bin/python3", adapter: String) -> String {
    "RV_BINARY=\(rv) \(adapterLauncher)\(rv) hook --host claude --adapter \(interpreter) \(adapter)"
        + " || \(adapterLauncher)\(interpreter) -I -S \(adapter) \"$?\""
}

func makeExecutable(_ url: URL, contents: String = "#!/bin/sh\n") throws {
    try writeExecutableScript(at: url, source: contents)
}

private func fixtureLoginHome() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-setup-login-\(UUID().uuidString)", isDirectory: true)
    let hook = root.appendingPathComponent(".grok/hooks/rv.json")
    try FileManager.default.createDirectory(
        at: hook.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "{\"hooks\":[]}\n".write(to: hook, atomically: true, encoding: .utf8)
    return root
}

@Test func setup_hostless_createsNoHostTrees_andPrintsSetupLine() throws {
    let foreignHome = try fixtureLoginHome()
    defer { try? FileManager.default.removeItem(at: foreignHome) }
    let foreignHook = foreignHome.appendingPathComponent(".grok/hooks/rv.json")
    let before = try Data(contentsOf: foreignHook)
    try withTempHome { home, layout, launchctl in
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout == setupRobotHostlessLine + "\n")
        #expect(FileManager.default.fileExists(atPath: layout.grokDirectory) == false)
        #expect(FileManager.default.fileExists(atPath: layout.piDirectory) == false)
        #expect(FileManager.default.fileExists(atPath: layout.openCodeDirectory) == false)
        #expect(FileManager.default.fileExists(atPath: layout.claudeDirectory) == false)
        #expect(FileManager.default.fileExists(atPath: layout.configDirectory))
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent))
        let plist = try String(contentsOfFile: layout.launchAgent, encoding: .utf8)
        #expect(plist.contains(home.appendingPathComponent("rvd").path))
        try expectAlwaysOnLaunchAgent(layout.launchAgent, rvdPath: home.appendingPathComponent("rvd").path)
        #expect(launchctl.bootstraps.count == 1)
        let analytics = AnalyticsPaths(
            configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        )
        #expect(FileManager.default.fileExists(atPath: analytics.identityFile.path) == false)
        #expect(FileManager.default.fileExists(atPath: analytics.hostsFile.path) == false)
    }
    let after = try Data(contentsOf: foreignHook)
    #expect(before == after)
}

@Test func setup_grokOnly_writesOwnedPayloadWithBakedPath() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout == setupRobotCompleteLine + "\n")
        let body = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        #expect(body == (try HookHost.grok.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(body.contains("\"matcher\"") == false)
        #expect(FileManager.default.fileExists(atPath: layout.piExtension) == false)
        let extras = try FileManager.default.contentsOfDirectory(atPath: layout.grokDirectory)
        #expect(extras == ["hooks"])
        let hooks = try FileManager.default.contentsOfDirectory(atPath: layout.grokDirectory + "/hooks")
        #expect(hooks == ["rv.json"])
        #expect(launchctl.bootstraps.isEmpty == false)
    }
}

@Test func setup_piOnly_writesOwnedPayloadAndNoSettings() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let body = try String(contentsOfFile: layout.piExtension, encoding: .utf8)
        #expect(body == (try HookHost.pi.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(FileManager.default.fileExists(atPath: layout.piDirectory + "/settings.json") == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

@Test func setup_openCodeOnly_writesOwnedPayloadWithBakedPath() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.openCodeDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let body = try String(contentsOfFile: layout.openCodePlugin, encoding: .utf8)
        #expect(body == (try HookHost.opencode.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        let tui = try String(contentsOfFile: layout.openCodeTuiPlugin, encoding: .utf8)
        #expect(tui.contains("DialogConfirm"))
        #expect(tui.contains("RV · Ask"))
        #expect(tui.contains("server:"))
        #expect(tui.contains("permission.ask") == false)
        let askTui = try String(
            contentsOfFile: layout.openCodeTuiAskPackage + "/tui.js",
            encoding: .utf8
        )
        #expect(askTui.contains("tui: plugin.server"))
        #expect(askTui.contains("permission.ask") == false)
        let config = try String(contentsOfFile: layout.openCodeConfig, encoding: .utf8)
        #expect(config.contains("rv-guard-tui-ask"))
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
        // OpenCode 2's rv panel: a plugin directory beside rv-guard.js.
        let tuiPart = layout.openCodeDirectory + "/plugins/rv-tui"
        #expect(try String(contentsOfFile: tuiPart + "/tui.js", encoding: .utf8)
            == (try HostAdapterResources.loadOpenCodeTui()))
        #expect(try String(contentsOfFile: tuiPart + "/index.js", encoding: .utf8).contains("id: \"rv-tui\""))
        #expect(try String(contentsOfFile: tuiPart + "/package.json", encoding: .utf8).contains("\"module\""))

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.openCodePlugin) == false)
        #expect(FileManager.default.fileExists(atPath: layout.openCodeTuiPlugin) == false)
        #expect(FileManager.default.fileExists(atPath: layout.openCodeTuiAskPackage) == false)
        #expect(FileManager.default.fileExists(atPath: tuiPart) == false)
        #expect(FileManager.default.fileExists(atPath: layout.openCodeConfig) == false)
    }
}

@Test func setup_openClawOnly_writesPluginAndCompanions() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.openClawDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let body = try String(contentsOfFile: layout.openClawPlugin, encoding: .utf8)
        #expect(body == (try HookHost.openclaw.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(body.contains("before_tool_call"))
        #expect(body.contains("requireApproval") == false)
        let directory = (layout.openClawPlugin as NSString).deletingLastPathComponent
        let pluginJSON = try String(
            contentsOfFile: directory + "/openclaw.plugin.json",
            encoding: .utf8
        )
        let packageJSON = try String(contentsOfFile: directory + "/package.json", encoding: .utf8)
        #expect(pluginJSON.contains("\"onStartup\": true"))
        #expect(packageJSON.contains("\"./index.js\""))
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.openClawPlugin) == false)
        #expect(FileManager.default.fileExists(atPath: directory + "/openclaw.plugin.json") == false)
        #expect(FileManager.default.fileExists(atPath: directory + "/package.json") == false)
    }
}

@Test func setup_piOnly_writesThePackageFolderAndRetiresTheOldGuard() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        // rv's old single-file guard, and a foreign extension beside it.
        let extensions = (layout.piLegacyGuard as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: extensions, withIntermediateDirectories: true)
        let legacy = "spawn(RV_BINARY, [\"hook\", \"--host\", host]); const T = \"rv-decision\";\n"
        try legacy.write(toFile: layout.piLegacyGuard, atomically: true, encoding: .utf8)
        let foreign = extensions + "/mine.ts"
        try "export default function () {}\n".write(toFile: foreign, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let index = try String(contentsOfFile: layout.piExtension, encoding: .utf8)
        #expect(index == (try HookHost.pi.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(index == PiPackage.index(rvBinary: "/tmp/rv-bin/rv"))
        #expect(layout.piExtension.hasSuffix("/.pi/agent/extensions/rv/index.ts"))
        let manifest = try String(contentsOfFile: layout.piPackageManifest, encoding: .utf8)
        #expect(manifest == PiPackage.manifest)
        #expect(manifest.contains("\"./index.ts\""))
        let context = try String(contentsOfFile: layout.piPackageContext, encoding: .utf8)
        #expect(context == "{\"mode\":\"host\",\"rvBinary\":\"/tmp/rv-bin/rv\"}\n")
        #expect(FileManager.default.fileExists(atPath: layout.piLegacyGuard) == false)
        #expect(FileManager.default.fileExists(atPath: foreign))

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.piPackageDirectory) == false)
        #expect(FileManager.default.fileExists(atPath: foreign))
    }
}

@Test func setup_piLeavesAForeignRvGuardTs() throws {
    try withTempHome { home, layout, launchctl in
        let extensions = (layout.piLegacyGuard as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: extensions, withIntermediateDirectories: true)
        try "// someone else's guard\n".write(toFile: layout.piLegacyGuard, atomically: true, encoding: .utf8)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.piExtension))
        #expect(FileManager.default.fileExists(atPath: layout.piLegacyGuard))
        _ = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(FileManager.default.fileExists(atPath: layout.piLegacyGuard))
    }
}

@Test func uninstall_removesAnOldPiGuardWithNoPackage() throws {
    try withTempHome { home, layout, launchctl in
        let extensions = (layout.piLegacyGuard as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: extensions, withIntermediateDirectories: true)
        let legacy = "spawn(RV_BINARY, [\"hook\", \"--host\", host]); const T = \"rv-decision\";\n"
        try legacy.write(toFile: layout.piLegacyGuard, atomically: true, encoding: .utf8)
        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.piLegacyGuard) == false)
    }
}

@Test func setup_codexOnly_writesAdapterAndMergesHooksJSON() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.codexDirectory, withIntermediateDirectories: true)
        let foreign = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "other-guard evaluate", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try foreign.write(toFile: layout.codexHooksJSON, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let body = try String(contentsOfFile: layout.codexHook, encoding: .utf8)
        #expect(body == (try HookHost.codex.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(body.contains("\"decision\": \"block\"") || body.contains("\"decision\":\"block\""))
        #expect(body.contains("sys.exit(2)"))
        #expect(body.contains("sys.stderr"))
        #expect(body.contains("permissionDecision") == false)
        #expect(body.contains("\"ask\"") == false)
        #expect(body.contains("RV_BYPASS") == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)

        let settings = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.codexHooksJSON))
            ) as? [String: Any]
        )
        let hooksRoot = try #require(settings["hooks"] as? [String: Any])
        let pre = try #require(hooksRoot["PreToolUse"] as? [[String: Any]])
        #expect(pre.compactMap { $0["matcher"] as? String } == ["Bash", "Bash", "apply_patch"])
        let foreignHooks = try #require(pre[0]["hooks"] as? [[String: Any]])
        #expect(foreignHooks[0]["command"] as? String == "other-guard evaluate")
        for group in pre.dropFirst() {
            let rvHooks = try #require(group["hooks"] as? [[String: Any]])
            #expect(rvHooks[0]["type"] as? String == "command")
            #expect(rvHooks[0]["command"] as? String == "\(adapterLauncher)/usr/bin/python3 -I -S \(layout.codexHook)")
            #expect(rvHooks[0]["timeout"] as? Int == 18)
            #expect(rvHooks[0]["statusMessage"] as? String == "RV")
        }

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.codexHook) == false)
        let after = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.codexHooksJSON))
            ) as? [String: Any]
        )
        let afterHooks = try #require(after["hooks"] as? [String: Any])
        let afterPre = try #require(afterHooks["PreToolUse"] as? [[String: Any]])
        #expect(afterPre.count == 1)
        let kept = try #require(afterPre[0]["hooks"] as? [[String: Any]])
        #expect(kept[0]["command"] as? String == "other-guard evaluate")
    }
}

@Test func setup_museOnly_writesHooksFileAndMergesManagedKey() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.museDirectory, withIntermediateDirectories: true)
        let settings = """
        {"schema_version":1,"provider":"meta"}
        """
        try settings.write(toFile: layout.museSettings, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let body = try String(contentsOfFile: layout.museHooks, encoding: .utf8)
        #expect(body == (try HookHost.muse.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)

        let merged = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.museSettings))
            ) as? [String: Any]
        )
        #expect(merged["managed_hooks_path"] as? String == layout.museHooks)
        #expect(merged["provider"] as? String == "meta")
        #expect(merged["schema_version"] as? Int == 1)

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.museHooks) == false)
        let after = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.museSettings))
            ) as? [String: Any]
        )
        #expect(after["managed_hooks_path"] == nil)
        #expect(after["provider"] as? String == "meta")
        #expect(FileManager.default.fileExists(atPath: layout.museSettings))
    }
}

@Test func setup_museForeignKey_skipsWithoutWriting() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.museDirectory, withIntermediateDirectories: true)
        let settings = """
        {"schema_version":1,"managed_hooks_path":"/other/hooks.json"}
        """
        try settings.write(toFile: layout.museSettings, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.museHooks) == false)
        #expect(try String(contentsOfFile: layout.museSettings, encoding: .utf8) == settings)
    }
}

@Test func setup_museWithoutSettings_skipsWithoutSeeding() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.museDirectory, withIntermediateDirectories: true)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.museHooks) == false)
        #expect(FileManager.default.fileExists(atPath: layout.museSettings) == false)
    }
}

@Test func setup_cursorOnly_writesAdapterAndMergesHooksJSON() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.cursorDirectory, withIntermediateDirectories: true)
        let foreign = """
        {
          "version": 1,
          "hooks": {
            "beforeShellExecution": [
              { "command": "other-guard evaluate", "timeout": 10 }
            ]
          }
        }
        """
        try foreign.write(toFile: layout.cursorHooksJSON, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let body = try String(contentsOfFile: layout.cursorHook, encoding: .utf8)
        #expect(body == (try HookHost.cursor.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(body.contains("\"permission\"") || body.contains("'permission'"))
        #expect(body.contains("\"deny\"") || body.contains("'deny'"))
        #expect(body.contains("user_message"))
        #expect(body.contains("agent_message"))
        #expect(body.contains("sys.exit(0)"))
        #expect(body.contains("\"decision\": \"block\"") == false)
        #expect(body.contains("\"decision\":\"block\"") == false)
        #expect(body.contains("\"permissionDecision\"") == false)
        #expect(body.contains("'permissionDecision'") == false)
        #expect(body.contains("\"permission\": \"ask\"") == false)
        #expect(body.contains("'permission': 'ask'") == false)
        #expect(body.contains("RV_BYPASS") == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
        #expect(FileManager.default.fileExists(atPath: layout.codexHook) == false)

        let settings = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.cursorHooksJSON))
            ) as? [String: Any]
        )
        #expect(settings["version"] as? Int == 1)
        let hooksRoot = try #require(settings["hooks"] as? [String: Any])
        let before = try #require(hooksRoot["beforeShellExecution"] as? [[String: Any]])
        #expect(before.count == 2)
        #expect(before[0]["command"] as? String == "other-guard evaluate")
        #expect(before[1]["command"] as? String == "\(adapterLauncher)/usr/bin/python3 -I -S \(layout.cursorHook)")
        #expect(before[1]["timeout"] as? Int == 18)
        #expect(before[1]["failClosed"] as? Bool == true)
        #expect(hooksRoot["PreToolUse"] == nil)
        let preToolUse = try #require(hooksRoot["preToolUse"] as? [[String: Any]])
        #expect(preToolUse.count == 1)
        #expect(preToolUse[0]["command"] as? String == "\(adapterLauncher)/usr/bin/python3 -I -S \(layout.cursorHook)")
        #expect(preToolUse[0]["failClosed"] as? Bool == true)
        let reads = try #require(hooksRoot["beforeReadFile"] as? [[String: Any]])
        #expect(reads.count == 1)
        #expect(reads[0]["command"] as? String == "\(adapterLauncher)/usr/bin/python3 -I -S \(layout.cursorHook)")
        #expect(reads[0]["failClosed"] as? Bool == true)

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.cursorHook) == false)
        let after = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.cursorHooksJSON))
            ) as? [String: Any]
        )
        let afterHooks = try #require(after["hooks"] as? [String: Any])
        let afterBefore = try #require(afterHooks["beforeShellExecution"] as? [[String: Any]])
        #expect(afterBefore.count == 1)
        #expect(afterBefore[0]["command"] as? String == "other-guard evaluate")
        #expect(afterHooks["preToolUse"] == nil)
    }
}

@Test func setup_antigravityOnly_mergesGroupedAndStripsOnUninstall() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.antigravityDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: (layout.antigravityHooksJSON as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        let foreign = """
        {
          "other-hook": {
            "enabled": true,
            "PreToolUse": [
              {
                "matcher": "run_command",
                "hooks": [
                  { "type": "command", "command": "other-guard evaluate", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try foreign.write(toFile: layout.antigravityHooksJSON, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let adapterPath = AntigravityHooksMerge.adapterPath(hooksPath: layout.antigravityHooksJSON)
        let body = try String(contentsOfFile: adapterPath, encoding: .utf8)
        #expect(body == (try HookHost.antigravity.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(body.contains("toolCall"))
        #expect(body.contains("\"run_command\""))
        #expect(body.contains("sys.exit(0)"))
        #expect(body.contains("sys.exit(2)") == false)
        #expect(body.contains("RV_BYPASS") == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
        #expect(FileManager.default.fileExists(atPath: layout.claudeSettings) == false)

        let hooks = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.antigravityHooksJSON))
            ) as? [String: Any]
        )
        #expect(hooks["other-hook"] as? [String: Any] != nil)
        let group = try #require(hooks["rv-guard"] as? [String: Any])
        #expect(group["enabled"] as? Bool == true)
        let pre = try #require(group["PreToolUse"] as? [[String: Any]])
        #expect(pre.count == 5)
        #expect(pre.map { $0["matcher"] as? String } == AntigravityHooksMerge.matchers)
        let inner = try #require(pre[0]["hooks"] as? [[String: Any]])
        #expect(inner[0]["command"] as? String == "RV_BINARY=/tmp/rv-bin/rv \(adapterLauncher)/usr/bin/python3 -I -S \(adapterPath)")
        #expect(inner[0]["timeout"] as? Int == 18)

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: adapterPath) == false)
        let after = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: URL(fileURLWithPath: layout.antigravityHooksJSON))
            ) as? [String: Any]
        )
        #expect(after["rv-guard"] == nil)
        let afterForeign = try #require(after["other-hook"] as? [String: Any])
        let afterPre = try #require(afterForeign["PreToolUse"] as? [[String: Any]])
        #expect(afterPre.count == 1)
        let kept = try #require(afterPre[0]["hooks"] as? [[String: Any]])
        #expect(kept[0]["command"] as? String == "other-guard evaluate")
    }
}

@Test func setup_antigravityDetectedByExecutableOnly() throws {
    try withTempHome { home, layout, launchctl in
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try makeExecutable(bin.appendingPathComponent("agy"))

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, pathEntries: [bin.path]))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.antigravityHooksJSON))
        let adapterPath = AntigravityHooksMerge.adapterPath(hooksPath: layout.antigravityHooksJSON)
        #expect(FileManager.default.fileExists(atPath: adapterPath))
    }
}

@Test func setup_hermesOnly_writesPluginAndCompanion() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.hermesDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        let body = try String(contentsOfFile: layout.hermesPlugin, encoding: .utf8)
        #expect(body == (try HookHost.hermes.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(body.contains("pre_tool_call"))
        #expect(body.contains("\"action\": \"approve\"") == false)
        let directory = (layout.hermesPlugin as NSString).deletingLastPathComponent
        let pluginYAML = try String(contentsOfFile: directory + "/plugin.yaml", encoding: .utf8)
        #expect(pluginYAML.contains("provides_hooks:"))
        #expect(pluginYAML.contains("pre_tool_call"))
        #expect(pluginYAML.contains("name: rv-guard"))
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.hermesPlugin) == false)
        #expect(FileManager.default.fileExists(atPath: directory + "/plugin.yaml") == false)
    }
}

@Test func setup_occupiedOwnedName_skipsAndLeavesBytes() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory + "/hooks", withIntermediateDirectories: true)
        let foreign = "{\"hooks\":[]}\n"
        try foreign.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied grok hook."))
        let after = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        #expect(after == foreign)
    }
}

@Test func setup_force_replacesOccupiedOwnedNameAndKeepsBackup() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        let foreign = "{\"hooks\":[]}\n"
        try foreign.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), force: true)

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied grok hook.") == false)
        let wired = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        #expect(wired == (try HookHost.grok.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        let backup = try String(contentsOfFile: layout.grokHook + ".bak", encoding: .utf8)
        #expect(backup == foreign)
    }
}

@Test func setup_force_replacesOccupiedSymlinkWithoutLeavingLink() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: layout.grokHook,
            withDestinationPath: "/nonexistent/foreign-adapter"
        )

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), force: true)

        #expect(outcome.exitCode == 0)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: layout.grokHook)) == nil)
        let wired = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        #expect(wired == (try HookHost.grok.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
        #expect(FileManager.default.fileExists(atPath: layout.grokHook + ".bak") == false)
    }
}

@Test func setup_force_leavesForeignSiblingUntouched() throws {
    try withTempHome { home, layout, launchctl in
        let hooks = layout.grokDirectory + "/hooks"
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        let sibling = hooks + "/other.json"
        try "{\"foreign\":true}\n".write(toFile: sibling, atomically: true, encoding: .utf8)
        try "{\"hooks\":[]}\n".write(toFile: layout.grokHook, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), force: true)

        #expect(outcome.exitCode == 0)
        #expect(try String(contentsOfFile: sibling, encoding: .utf8) == "{\"foreign\":true}\n")
        #expect(
            try String(contentsOfFile: layout.grokHook, encoding: .utf8)
                == (try HookHost.grok.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv"))
        )
    }
}

@Test func setup_danglingSymlinkAtOwnedNameIsOccupiedAndPreserved() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        let target = "/nonexistent/foreign-adapter"
        try FileManager.default.createSymbolicLink(
            atPath: layout.grokHook,
            withDestinationPath: target
        )

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied grok hook."))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: layout.grokHook) == target)
    }
}

@Test func setup_foreignSibling_untouched_andWritesOwnedHook() throws {
    try withTempHome { home, layout, launchctl in
        let hooks = layout.grokDirectory + "/hooks"
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        let sibling = hooks + "/other.json"
        try "{\"foreign\":true}\n".write(toFile: sibling, atomically: true, encoding: .utf8)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook))
        let siblingAfter = try String(contentsOfFile: sibling, encoding: .utf8)
        #expect(siblingAfter == "{\"foreign\":true}\n")
    }
}

@Test func setup_idempotent_secondRunIsQuietAndDoesNotDuplicate() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let first = SetupRun.setup(env(home: home, launchctl: launchctl))
        let firstBody = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        let second = SetupRun.setup(env(home: home, launchctl: launchctl))
        let secondBody = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        #expect(first.exitCode == 0)
        #expect(second.exitCode == 0)
        #expect(second.stdout == "")
        #expect(firstBody == secondBody)
    }
}

@Test func setup_rewritesMovedBinaryPath() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl, rvPath: "/old/rv"))
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, rvPath: "/new/rv"))
        let grok = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        let pi = try String(contentsOfFile: layout.piExtension, encoding: .utf8)
        #expect(outcome.exitCode == 0)
        #expect(grok.contains("/new/rv"))
        #expect(grok.contains("/old/rv") == false)
        #expect(pi.contains("/new/rv"))
        #expect(pi.contains("/old/rv") == false)
    }
}

@Test func uninstall_removesOwnedFiles_leavesForeignSibling() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory + "/hooks", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        try "{\"foreign\":true}\n".write(
            toFile: layout.grokDirectory + "/hooks/other.json",
            atomically: true,
            encoding: .utf8
        )
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        try FileManager.default.createDirectory(
            atPath: (layout.localRv as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "bin".write(toFile: layout.localRv, atomically: true, encoding: .utf8)
        try "bin".write(toFile: layout.localRvCli, atomically: true, encoding: .utf8)
        try "bin".write(toFile: layout.localRvd, atomically: true, encoding: .utf8)
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
        #expect(FileManager.default.fileExists(atPath: layout.piExtension) == false)
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent) == false)
        #expect(FileManager.default.fileExists(atPath: layout.configDirectory) == false)
        #expect(FileManager.default.fileExists(atPath: layout.localRv) == false)
        #expect(FileManager.default.fileExists(atPath: layout.localRvCli) == false)
        #expect(FileManager.default.fileExists(atPath: layout.localRvd) == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokDirectory + "/hooks/other.json"))
        #expect(FileManager.default.fileExists(atPath: layout.grokDirectory))
        #expect(launchctl.bootouts.contains(SetupRun.launchAgentLabel))
    }
}

@Test func uninstall_removesPolicyArtifactsAndLocks() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.configDirectory,
            withIntermediateDirectories: true
        )
        let configDir = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        for artifact in RVPolicyPaths.uninstallArtifacts(inConfigDir: configDir) {
            try "x".write(to: artifact, atomically: true, encoding: .utf8)
        }
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        for artifact in RVPolicyPaths.uninstallArtifacts(inConfigDir: configDir) {
            #expect(FileManager.default.fileExists(atPath: artifact.path) == false)
        }
        #expect(FileManager.default.fileExists(atPath: layout.configDirectory) == false)
    }
}

@Test func uninstall_removesAnalyticsConfigJson() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.configDirectory,
            withIntermediateDirectories: true
        )
        let configDir = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        let analytics = AnalyticsPaths(configDirectory: configDir)
        for artifact in analytics.uninstallArtifacts {
            try "x".write(to: artifact, atomically: true, encoding: .utf8)
        }
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        for artifact in analytics.uninstallArtifacts {
            #expect(FileManager.default.fileExists(atPath: artifact.path) == false)
        }
        #expect(FileManager.default.fileExists(atPath: layout.configDirectory) == false)
    }
}

@Test func uninstall_preservesForeignContentInPreexistingConfigDirectory() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.configDirectory,
            withIntermediateDirectories: true
        )
        let foreignPath = layout.configDirectory + "/user-settings"
        let sentinel = "keep me\n"
        try sentinel.write(toFile: foreignPath, atomically: true, encoding: .utf8)

        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(try String(contentsOfFile: foreignPath, encoding: .utf8) == sentinel)
        #expect(FileManager.default.fileExists(atPath: layout.configDirectory))
    }
}

@Test func uninstall_preservesOccupiedAdapterAtOwnedName() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        let foreign = "{\"hooks\":[]}\n"
        try foreign.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)

        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(try String(contentsOfFile: layout.grokHook, encoding: .utf8) == foreign)
    }
}

@Test func uninstall_preservesOccupiedDanglingSymlinkAtOwnedName() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        let target = "/nonexistent/foreign-adapter"
        try FileManager.default.createSymbolicLink(
            atPath: layout.grokHook,
            withDestinationPath: target
        )

        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: layout.grokHook) == target)
    }
}

@Test func uninstall_isIdempotentWhenAlreadyGone() throws {
    try withTempHome { home, _, launchctl in
        let first = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        let second = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(first.exitCode == 0)
        #expect(second.exitCode == 0)
        #expect(first.stdout == uninstallRobotAlreadyCleanLine + "\n")
        #expect(second.stdout == uninstallRobotAlreadyCleanLine + "\n")
    }
}

@Test func setup_doesNotTouchLaunchdWhenHomeIsNotLogin() throws {
    try withTempHome { home, layout, launchctl in
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, touchLaunchd: false))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent))
        #expect(launchctl.bootstraps.isEmpty)
    }
}

@Test func setup_detectsGrokOnPathWithoutPrecreatedTree() throws {
    try withTempHome { home, layout, launchctl in
        let bin = home.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let grok = bin.appendingPathComponent("grok")
        try "#!/bin/sh\n".write(to: grok, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: grok.path)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, pathEntries: [bin.path]))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook))
    }
}

@Test func setup_custodianLaunchAgentTemplate_rendersEmbeddedResource() throws {
    let plist = try LaunchAgentTemplate.renderedCustodian(custodianPath: "/opt/RVApprovals.app/Contents/MacOS/rv-mcp-custodian")
    #expect(plist.contains("/opt/RVApprovals.app/Contents/MacOS/rv-mcp-custodian"))
    #expect(plist.contains("@CUSTODIAN_PATH@") == false)
    let keys = try launchdPlist(plist)
    #expect(keys["Label"] as? String == "dev.rv.mcp-custodian")
    #expect(keys["KeepAlive"] as? Bool == false)
    #expect(keys["RunAtLoad"] as? Bool == false)
    let services = try #require(keys["MachServices"] as? [String: Bool])
    #expect(services["dev.rv.mcp-custodian"] == true)
}

@Test func setup_writesCustodianLaunchAgentOnlyWhenBundleExists() throws {
    try withTempHome { home, layout, launchctl in
        let absent = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(absent.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.custodianLaunchAgent) == false)

        let macOS = (layout.custodianAppExecutable as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: macOS, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(toFile: layout.custodianAppExecutable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: layout.custodianAppExecutable)

        let present = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(present.exitCode == 0)
        let plist = try String(contentsOfFile: layout.custodianLaunchAgent, encoding: .utf8)
        #expect(plist.contains(layout.custodianAppExecutable))
    }
}

@Test func setup_writeLaunchAgentLeavesTheCustodianAlone() throws {
    // `rv service restart` calls writeLaunchAgent; it must reload rvd
    // only, never boot out the
    // custodian (that would kill an approval waiting on Touch ID).
    try withTempHome { home, layout, launchctl in
        let macOS = (layout.custodianAppExecutable as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: macOS, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(toFile: layout.custodianAppExecutable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: layout.custodianAppExecutable)

        _ = try SetupRun.writeLaunchAgent(
            env: env(home: home, launchctl: launchctl), layout: layout,
            files: FileOps(fileManager: .default))

        #expect(FileManager.default.fileExists(atPath: layout.custodianLaunchAgent) == false)
        #expect(launchctl.bootouts.contains(SetupRun.custodianLaunchAgentLabel) == false)
        #expect(launchctl.bootstraps.contains { $0.path == layout.custodianLaunchAgent } == false)
        #expect(launchctl.bootstraps.contains { $0.path == layout.launchAgent })
    }
}

@Test func setup_launchAgentTemplate_rendersEmbeddedResource() throws {
    let plist = try LaunchAgentTemplate.rendered(rvdPath: "/opt/rvd")
    #expect(plist.contains("/opt/rvd"))
    #expect(plist.contains("@RVD_PATH@") == false)
    let keys = try launchdPlist(plist)
    #expect(keepAlivePathState(keys) == ["/opt/rvd": true])
    #expect(keys["RunAtLoad"] as? Bool == true)
    #expect(plist.contains("<key>LimitLoadToSessionType</key>"))
    #expect(plist.contains("<string>Aqua</string>"))
    #expect(plist.contains("<string>Background</string>"))
}

@Test func setup_bakesCHookPathNotRvCli() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: layout.openCodeDirectory,
            withIntermediateDirectories: true
        )
        let rvPath = layout.localRv
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, rvPath: rvPath))
        #expect(outcome.exitCode == 0)
        let grok = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        let pi = try String(contentsOfFile: layout.piExtension, encoding: .utf8)
        let openCode = try String(contentsOfFile: layout.openCodePlugin, encoding: .utf8)
        #expect(grok.contains("\(rvPath) hook --host grok"))
        #expect(pi.contains(rvPath))
        #expect(pi.contains("\"hook\""))
        #expect(pi.contains("\"--host\""))
        #expect(openCode.contains(rvPath))
        #expect(openCode.contains("\"hook\""))
        #expect(openCode.contains("\"--host\""))
        #expect(grok.contains("rv-cli") == false)
        #expect(pi.contains("rv-cli") == false)
        #expect(openCode.contains("rv-cli") == false)
        #expect(layout.localRvCli.hasSuffix("/.local/bin/rv-cli"))
    }
}

@Test func setup_resolveRv_ignoresPATH_bakesHomeLocalBin() throws {
    try withTempHome { home, layout, _ in
        let decoyDir = home.appendingPathComponent("cellar/bin", isDirectory: true)
        try makeExecutable(decoyDir.appendingPathComponent("rv"), contents: "decoy-rv")
        let resolved = SetupEnvironment.resolveRv(home: home.path)
        #expect(resolved == home.path + "/.local/bin/rv")
        #expect(layout.localRvCli == home.path + "/.local/bin/rv-cli")
    }
}

@Test func setup_resolveRvd_isHookSiblingInHomeLocalBin() throws {
    try withTempHome { home, layout, _ in
        // The hook `rv` pins the daemon to its sibling `rvd`; the plist must
        // name that same binary, never the `rvd` beside a `.build` rv-cli.
        #expect(SetupEnvironment.resolveRvd(home: home.path) == layout.localRvd)
        #expect(
            (SetupEnvironment.resolveRv(home: home.path) as NSString).deletingLastPathComponent
                == (layout.localRvd as NSString).deletingLastPathComponent
        )
    }
}

@Test func setup_launchAgentProgramArguments_isSiblingRvdNotDecoy() throws {
    try withTempHome { home, layout, launchctl in
        let running = home.appendingPathComponent("running", isDirectory: true)
        let siblingRvd = running.appendingPathComponent("rvd")
        try makeExecutable(siblingRvd, contents: "sibling-rvd")
        let decoy = home.appendingPathComponent(".local/bin/rvd")
        try makeExecutable(decoy, contents: "decoy-rvd")
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, rvdPath: siblingRvd.path))
        #expect(outcome.exitCode == 0)
        let plist = try String(contentsOfFile: layout.launchAgent, encoding: .utf8)
        #expect(plist.contains(siblingRvd.path))
        #expect(plist.contains(decoy.path) == false)
        #expect(launchctl.bootstraps.isEmpty == false)
    }
}

@Test func setup_rvdMissingWhileOwningTheService_wiresNoHosts() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let missing = home.appendingPathComponent("missing-rvd").path
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, rvdPath: missing))
        #expect(outcome.exitCode == EX_UNAVAILABLE)
        #expect(outcome.stderr == "✕ rvd not found at \(missing).\n"
            + "\n"
            + "  No hooks were wired: rv wires agent hooks only once rvd answers.\n"
            + "  Fix: \(SetupRun.reinstallHint).\n"
            + "  Then rerun rv setup to wire agent hooks.\n")
        #expect(launchctl.bootstraps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

@Test func setup_isolatedHomeWithoutRvd_stillWritesHostsWithWarning() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let missing = home.appendingPathComponent("missing-rvd").path
        let outcome = SetupRun.setup(
            env(home: home, launchctl: launchctl, rvdPath: missing, touchLaunchd: false))
        #expect(outcome.exitCode == 0)
        #expect(launchctl.bootstraps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent) == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook))
        #expect(outcome.stdout.contains(setupRobotCompleteLine))
        // Hooks are wired with no daemon behind them: say so, with a repair.
        #expect(outcome.stderr.contains("rvd not found at \(missing)"))
        #expect(outcome.stderr.contains("fix: reinstall rv"))
    }
}

@Test func setup_occupiedGrokHookWithExtraHook_leavesBytesUnchanged() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        let rendered = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        let extra = rendered + "\nextra"
        try extra.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
        let before = try Data(contentsOf: URL(fileURLWithPath: layout.grokHook))
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied grok hook."))
        let after = try Data(contentsOf: URL(fileURLWithPath: layout.grokHook))
        #expect(after == before)
    }
}

@Test func setup_occupiedNonUTF8GrokHook_leavesBytesUnchanged() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        let bytes = Data([0xFF, 0xFE, 0x00, 0x80, 0x81])
        try bytes.write(to: URL(fileURLWithPath: layout.grokHook))
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied grok hook."))
        let after = try Data(contentsOf: URL(fileURLWithPath: layout.grokHook))
        #expect(after == bytes)
    }
}

@Test func setup_live_usesHOME() {
    let home = "/tmp/rv-setup-live-\(UUID().uuidString)"
    let env = SetupEnvironment.live(environment: ["HOME": home, "PATH": "/usr/bin:/bin"])
    #expect(env?.home.rawValue == home)
    #expect(env?.pathEntries == ["/usr/bin", "/bin"])
}

@Test func setup_live_emptyHOME_isNil() {
    #expect(HomeDirectory(validating: "") == nil)
    #expect(SetupEnvironment.live(environment: ["HOME": ""]) == nil)
    #expect(SetupEnvironment.live(environment: [:]) == nil)
}

@Test func setup_live_touchLaunchdFalseWhenHomeIsNotLogin() {
    let home = "/tmp/rv-setup-not-login-\(UUID().uuidString)"
    let env = SetupEnvironment.live(environment: ["HOME": home, "PATH": ""])
    #expect(env?.touchLaunchd == false)
    #expect(env?.touchSystemd == false)
#if os(Linux)
    #expect(env?.supervisor == .systemdUser)
#else
    #expect(env?.supervisor == .launchd)
#endif
}

@Test func setup_occupiedGrok_writesPi_joinsSkipOntoOneSuccessLine() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        let foreign = "{\"hooks\":[]}\n"
        try foreign.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.split(separator: "\n").count == 1)
        #expect(outcome.stdout == setupRobotCompleteLine + ", Skipped occupied grok hook.\n")
        let grokAfter = try String(contentsOfFile: layout.grokHook, encoding: .utf8)
        #expect(grokAfter == foreign)
        #expect(FileManager.default.fileExists(atPath: layout.piExtension))
        let pi = try String(contentsOfFile: layout.piExtension, encoding: .utf8)
        #expect(pi == (try HookHost.pi.adapterResource().rendered(rvPath: "/tmp/rv-bin/rv")))
    }
}

@Test func setupError_bridgesAdapterResourceFailureToHostKind() {
    #expect(SetupError(adapterResourceFailure: .missingTemplate(.grok)) == .adapterTemplateMissing(.grok))
    #expect(SetupError(adapterResourceFailure: .missingTemplate(.pi)) == .adapterTemplateMissing(.pi))
    #expect(SetupError(adapterResourceFailure: .missingTemplate(.opencode)) == .adapterTemplateMissing(.opencode))
}

@Test func setupFailureOutput_mapsEveryCaseToStderrLineAndExitCode() {
    let expected: [(SetupError, SetupFailureCommand, Int32, String)] = [
        (
            .adapterTemplateMissing(.pi),
            .setup,
            EX_DATAERR,
            "✕ Missing pi adapter template.\n"
        ),
        (
            .launchAgentTemplateMissing,
            .setup,
            EX_DATAERR,
            "✕ Missing LaunchAgent template.\n"
        ),
        (
            .systemdUnitTemplateMissing,
            .setup,
            EX_DATAERR,
            "✕ Missing systemd unit template.\n"
        ),
        (
            .configDirectoryCreateFailed,
            .setup,
            EX_CANTCREAT,
            "✕ Unable to create config directory.\n"
        ),
        (
            .hostHookClearFailed(.grok),
            .setup,
            EX_CANTCREAT,
            "✕ Unable to clear occupied grok hook.\n"
        ),
        (
            .hostHookOccupiedNeedsForce(.claude),
            .setup,
            EX_CANTCREAT,
            "✕ Occupied claude hook; rerun with --force.\n"
        ),
        (
            .hostHookWriteFailed(.opencode),
            .setup,
            EX_CANTCREAT,
            "✕ Unable to write opencode hook.\n"
        ),
        (
            .hostHookRemoveFailed(.grok),
            .hostMode,
            EX_CANTCREAT,
            "✕ Unable to remove grok hook.\n"
        ),
        (
            .launchAgentWriteFailed,
            .setup,
            EX_CANTCREAT,
            "✕ Unable to write LaunchAgent.\n"
        ),
        (
            .launchctlApplyFailed(.bootstrap),
            .setup,
            EX_UNAVAILABLE,
            "✕ Unable to load LaunchAgent.\n"
                + "\n"
                + "  Fix: rv service restart from a logged-in desktop session (not SSH); rv doctor shows the "
                + "cause.\n"
        ),
        (
            .launchctlApplyFailed(.bootstrap),
            .serviceRestart,
            EX_UNAVAILABLE,
            "✕ Unable to load LaunchAgent.\n"
                + "\n"
                + "  Fix: rv service restart from a logged-in desktop session (not SSH); rv doctor shows the "
                + "cause.\n"
        ),
        (
            .notInstalledCopy(running: "/src/.build/debug/rv-cli", installedRv: "/h/.local/bin/rv"),
            .setup,
            EX_USAGE,
            "✕ /src/.build/debug/rv-cli is not the installed rv.\n"
                + "\n"
                + "  Hooks only trust the rvd beside /h/.local/bin/rv.\n"
                + "  Fix: install this build first (install.sh), then run /h/.local/bin/rv setup.\n"
        ),
        (
            .rvdMissing("/h/.local/bin/rvd"),
            .serviceRestart,
            EX_UNAVAILABLE,
            "✕ rvd not found at /h/.local/bin/rvd.\n"
                + "\n"
                + "  Fix: reinstall rv (curl -fsSL https://rykanv.com/install | sh).\n"
        ),
        (
            .launchctlApplyFailed(.bootout),
            .uninstall,
            EX_UNAVAILABLE,
            "✕ Unable to unload LaunchAgent.\n"
        ),
        (
            .systemdUnitWriteFailed,
            .setup,
            EX_CANTCREAT,
            "✕ Unable to write systemd unit.\n"
        ),
        (
            .systemdApplyFailed(.enable),
            .setup,
            EX_UNAVAILABLE,
            "✕ Unable to enable systemd unit.\n"
                + "\n"
                + "  Fix: systemctl --user enable --now dev.rv.evaluate.service from a login session with a "
                + "user systemd manager; journalctl --user -u dev.rv.evaluate.service and rv doctor show the "
                + "cause.\n"
        ),
        (
            .systemdApplyFailed(.disable),
            .uninstall,
            EX_UNAVAILABLE,
            "✕ Unable to disable systemd unit.\n"
        ),
        (
            .systemdApplyFailed(.restart),
            .serviceRestart,
            EX_UNAVAILABLE,
            "✕ Unable to restart systemd unit.\n"
                + "\n"
                + "  Fix: rv setup installs dev.rv.evaluate.service; journalctl --user -u "
                + "dev.rv.evaluate.service and rv doctor show the cause.\n"
        ),
        (
            .directStartFailed(rvdPath: "/h/.local/bin/rvd"),
            .serviceStart,
            EX_UNAVAILABLE,
            "✕ Unable to start rvd (no systemd user manager is running, so rv starts rvd itself).\n"
                + "\n"
                + "  Fix: run /h/.local/bin/rvd --socket --idle-exit-seconds=31536000 in a terminal to see "
                + "why; rv doctor shows the cause.\n"
        ),
        (
            .directRvdNotAnswering(rvdPath: "/h/.local/bin/rvd", logPath: "/h/.local/state/rv/rvd.log"),
            .setup,
            EX_UNAVAILABLE,
            "✕ rvd did not answer within 10 seconds of starting it (no systemd user manager is "
                + "running, so rv starts rvd itself).\n"
                + "\n"
                + "  Fix: read /h/.local/state/rv/rvd.log, or run /h/.local/bin/rvd --socket "
                + "--idle-exit-seconds=31536000 in a terminal to see why; rv doctor shows the cause.\n"
        ),
        (
            .userRuntimeDirectoryMissing(directory: "/run/user/4242", uid: 4242),
            .serviceStart,
            EX_UNAVAILABLE,
            "✕ XDG_RUNTIME_DIR is unset and /run/user/4242 does not exist: no login manager (logind) "
                + "created it, and only root can; rvd keeps its socket there, so rv did not start it.\n"
                + "\n"
                + "  Fix: as root, install -d -m 0755 /run/user && install -d -m 0700 -o 4242 "
                + "/run/user/4242; or set XDG_RUNTIME_DIR to a directory only you can access, for rvd and "
                + "for your agents.\n"
                + "  /run is usually a tmpfs, so /run/user/4242 must be made again after a reboot or "
                + "container restart.\n"
        ),
        (
            .serviceDown(.serviceNotAnswering(.systemdUser), alreadyWired: [.claude, .codex]),
            .setup,
            EX_UNAVAILABLE,
            "✕ rvd did not answer within 10 seconds of starting the service.\n"
                + "\n"
                + "  No new hooks were wired; hooks already wired before this run (claude, codex) were left "
                + "in place, so those agents are blocked until rvd answers.\n"
                + "  Fix: systemctl --user restart dev.rv.evaluate.service; journalctl --user -u "
                + "dev.rv.evaluate.service and rv doctor show the cause.\n"
                + "  Then rerun rv setup to wire agent hooks.\n"
        ),
        (
            .ownedPathStillExists,
            .uninstall,
            EX_SOFTWARE,
            "✕ Owned path still exists.\n"
        ),
        (
            .inspectionFailed,
            .uninstall,
            EX_SOFTWARE,
            "✕ Unable to inspect Host adapters.\n"
        ),
    ]
    for (error, command, exitCode, stderr) in expected {
        let output = setupFailureOutput(error, command: command)
        #expect(output.stderr == stderr)
        #expect(output.exitCode == exitCode)
    }
}

@Test func setup_launchctlBootstrapFails_mapsToUnavailableExitAndKindLine() throws {
    try withTempHome { home, _, _ in
        let outcome = SetupRun.setup(env(home: home, launchctl: FailingLaunchctl()))
        #expect(outcome.stdout.isEmpty)
        #expect(outcome.stderr.hasPrefix("✕ Unable to load LaunchAgent.\n"))
        #expect(outcome.exitCode == EX_UNAVAILABLE)
    }
}

@Test func uninstall_launchctlBootoutFails_mapsToUnavailableExitAndKindLine() throws {
    try withTempHome { home, _, _ in
        let outcome = SetupRun.uninstall(env(home: home, launchctl: FailingLaunchctl()))
        #expect(outcome.stdout.isEmpty)
        #expect(outcome.stderr == "✕ Unable to unload LaunchAgent.\n")
        #expect(outcome.exitCode == EX_UNAVAILABLE)
    }
}

@Test func setup_configDirectoryBlockedByFile_mapsToCannotCreateExit() throws {
    try withTempHome { home, layout, launchctl in
        let configParent = home.appendingPathComponent(".config", isDirectory: true)
        try FileManager.default.createDirectory(at: configParent, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: layout.configDirectory))

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.stderr == "✕ Unable to create config directory.\n")
        #expect(outcome.exitCode == EX_CANTCREAT)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent) == false)
    }
}

@Test func setup_force_clearFailureInReadOnlyHooksDir_mapsToCannotCreateExit() throws {
    try withTempHome { home, layout, launchctl in
        let hooks = layout.grokDirectory + "/hooks"
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        try "{\"hooks\":[]}\n".write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: hooks)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks)
        }

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), force: true)

        #expect(outcome.stderr == "✕ Unable to clear occupied grok hook.\n")
        #expect(outcome.exitCode == EX_CANTCREAT)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook))
        // The service is proven up before any host is touched.
        #expect(launchctl.bootstraps.isEmpty == false)
    }
}

@Test func setup_writeFailureInReadOnlyHooksDir_mapsToCannotCreateExit() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory,
            withIntermediateDirectories: true
        )
        let hooks = layout.grokDirectory + "/hooks"
        try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: hooks)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks)
        }

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.stderr == "✕ Unable to write grok hook.\n")
        #expect(outcome.exitCode == EX_CANTCREAT)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

@Test func setup_plistWriteFailureInReadOnlyLaunchAgentsDir_mapsToCannotCreateExit() throws {
    try withTempHome { home, layout, launchctl in
        let agents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: agents.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agents.path)
        }

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.stderr == "✕ Unable to write LaunchAgent.\n"
            + "\n"
            + "  No hooks were wired: rv wires agent hooks only once rvd answers.\n"
            + "  Then rerun rv setup to wire agent hooks.\n")
        #expect(outcome.exitCode == EX_CANTCREAT)
        #expect(launchctl.bootstraps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

struct AlreadyRegisteredLaunchctl: LaunchctlApplying {
    func bootstrap(domain _: String, plist _: URL) throws {
        throw LaunchctlError.nonZeroExit(5)
    }

    func bootout(domain _: String, label _: String) throws {}

    func isLoaded(domain: String, label _: String) -> Bool {
        domain.hasPrefix("gui/")
    }
}

final class GuiMissUserOKLaunchctl: LaunchctlApplying {
    private(set) var bootstrapDomains: [String] = []

    func bootstrap(domain: String, plist _: URL) throws {
        bootstrapDomains.append(domain)
        if domain.hasPrefix("gui/") {
            throw LaunchctlError.nonZeroExit(125)
        }
    }

    func bootout(domain _: String, label _: String) throws {}

    /// SSH / Background session: no Aqua login, so no `gui/<uid>` domain.
    func domainExists(_ domain: String) -> Bool {
        domain.hasPrefix("gui/") == false
    }
}

@Test func setup_alreadyRegisteredLaunchAgent_isIdempotentSuccess() throws {
    try withTempHome { home, layout, _ in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: AlreadyRegisteredLaunchctl()))
        #expect(outcome.exitCode == 0)
        #expect(outcome.stderr.isEmpty)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook))
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent))
    }
}

@Test func setup_guiDomainMissing_bootstrapsUserDomainOnly() throws {
    try withTempHome { home, layout, _ in
        let launchctl = GuiMissUserOKLaunchctl()
        var environment = env(home: home, launchctl: launchctl)
        environment.uid = { 4242 }
        let outcome = SetupRun.setup(environment)
        #expect(outcome.exitCode == 0)
        #expect(launchctl.bootstrapDomains == ["user/4242"])
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent))
    }
}

@Test func setup_launchctlBootstrapFails_wiresNoHosts() throws {
    try withTempHome { home, layout, _ in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: FailingLaunchctl()))
        #expect(outcome.stdout.isEmpty)
        #expect(outcome.stderr == "✕ Unable to load LaunchAgent.\n"
            + "\n"
            + "  No hooks were wired: rv wires agent hooks only once rvd answers.\n"
            + "  Fix: rv service restart from a logged-in desktop session (not SSH); rv doctor shows the "
            + "cause.\n"
            + "  Then rerun rv setup to wire agent hooks.\n")
        #expect(outcome.exitCode == EX_UNAVAILABLE)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

@Test func setup_rvdNeverAnswers_wiresNoHostsAndNamesTheFix() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        var environment = env(home: home, launchctl: launchctl)
        environment.serviceAnswers = { false }
        let outcome = SetupRun.setup(environment)
        #expect(outcome.exitCode == EX_TEMPFAIL)
        #expect(outcome.stdout.isEmpty)
        #expect(outcome.stderr == "✕ rvd did not answer within 10 seconds of starting the service.\n"
            + "\n"
            + "  No hooks were wired: rv wires agent hooks only once rvd answers.\n"
            + "  Fix: rv doctor (run from the logged-in desktop session, not SSH) and "
            + "~/Library/Logs/rv/rvd.log show why rvd is not answering.\n"
            + "  Then rerun rv setup to wire agent hooks.\n")
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
        #expect(launchctl.bootstraps.isEmpty == false, "the service was started before the probe")
    }
}

@Test func setup_provesRvdAnswersBeforeWritingAnyHook() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        var environment = env(home: home, launchctl: launchctl)
        nonisolated(unsafe) var hookExistedAtProbe: Bool?
        environment.serviceAnswers = {
            hookExistedAtProbe = FileManager.default.fileExists(atPath: layout.grokHook)
            return true
        }
        let outcome = SetupRun.setup(environment)
        #expect(outcome.exitCode == 0)
        #expect(hookExistedAtProbe == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook))
    }
}

@Test func setup_rvdDownLeavesEarlierHooksAndSaysAgentsAreBlocked() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        // Hooks only read as wired when the baked rv path is executable.
        let rv = home.appendingPathComponent(".local/bin/rv")
        try makeExecutable(rv, contents: "#!/bin/sh\n")
        try makeExecutable(home.appendingPathComponent(".local/bin/rv-cli"), contents: "#!/bin/sh\n")
        #expect(SetupRun.setup(env(home: home, launchctl: launchctl, rvPath: rv.path)).exitCode == 0)
        let before = try Data(contentsOf: URL(fileURLWithPath: layout.grokHook))

        var environment = env(home: home, launchctl: launchctl, rvPath: rv.path)
        environment.serviceAnswers = { false }
        let outcome = SetupRun.setup(environment)
        #expect(outcome.exitCode == EX_TEMPFAIL)
        #expect(outcome.stderr.contains(
            "No new hooks were wired; hooks already wired before this run (grok) were left in place, "
                + "so those agents are blocked until rvd answers"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: layout.grokHook)) == before)
    }
}

@Test func setup_rvdDown_movesAStoredWatchModeFirst_soEarlierHooksBlock() throws {
    // Watch mode is gone (0.4.0): setup moves a stored observe to the one
    // posture before the service step, so with rvd down the hooks already
    // wired block, and the message says so rather than "run unchecked".
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        let rv = home.appendingPathComponent(".local/bin/rv")
        try makeExecutable(rv, contents: "#!/bin/sh\n")
        try makeExecutable(home.appendingPathComponent(".local/bin/rv-cli"), contents: "#!/bin/sh\n")
        #expect(SetupRun.setup(env(home: home, launchctl: launchctl, rvPath: rv.path)).exitCode == 0)
        try Data(#"{"guard":{"mode":"observe"}}"#.utf8)
            .write(to: URL(fileURLWithPath: layout.configDirectory).appendingPathComponent("config.json"))

        var environment = env(home: home, launchctl: launchctl, rvPath: rv.path)
        environment.serviceAnswers = { false }
        let outcome = SetupRun.setup(environment)
        #expect(outcome.exitCode == EX_TEMPFAIL)
        #expect(outcome.stderr.contains(
            "hooks already wired before this run (grok) were left in place, "
                + "so those agents are blocked until rvd answers"))
        #expect(!outcome.stderr.contains("run unchecked"))
        let stored = try Data(contentsOf: URL(fileURLWithPath: layout.configDirectory).appendingPathComponent("config.json"))
        #expect(GuardConfig(jsonData: stored).mode == nil)
    }
}

@Test func serviceReadiness_pollsUntilTheProbeAnswers() {
    var probes = 0
    var slept: [TimeInterval] = []
    let answered = ServiceReadiness.wait(
        deadline: 10, pollInterval: 0.5, now: { Date(timeIntervalSince1970: 0) },
        sleep: { slept.append($0) }, probe: { probes += 1; return probes == 3 })
    #expect(answered)
    #expect(probes == 3)
    #expect(slept == [0.5, 0.5])
}

@Test func serviceReadiness_givesUpAtTheDeadline() {
    var clock = Date(timeIntervalSince1970: 0)
    var probes = 0
    let answered = ServiceReadiness.wait(
        deadline: 2, pollInterval: 0.5, now: { clock },
        sleep: { clock = clock.addingTimeInterval($0) }, probe: { probes += 1; return false })
    #expect(answered == false)
    #expect(probes == 5)
}

final class DomainRecordingLaunchctl: LaunchctlApplying {
    private(set) var bootstrapDomains: [String] = []
    private(set) var bootoutDomains: [String] = []

    func bootstrap(domain: String, plist _: URL) throws {
        bootstrapDomains.append(domain)
    }

    func bootout(domain: String, label _: String) throws {
        bootoutDomains.append(domain)
    }
}

@Test func setupFlow_missingHOME_failsOnceThroughInjectedFactory_withoutFilesystemAccess() {
    var consultations = 0
    let flow = SetupFlow(makeEnvironment: {
        consultations += 1
        return nil
    })
    let outcome = flow.run(SetupIntent(kind: .install))
    #expect(consultations == 1)
    #expect(outcome.stdout.isEmpty)
    #expect(outcome.stderr == "✕ HOME is not set, so rv cannot find its folder.\n")
    #expect(outcome.exitCode == 1)
}

@Test func setupFlow_uninstallMissingHOME_prefixesUninstall() {
    let outcome = SetupFlow(makeEnvironment: { nil }).run(SetupIntent(kind: .uninstall))
    #expect(outcome.stderr == "✕ HOME is not set, so rv cannot find its folder.\n")
    #expect(outcome.exitCode == 1)
}

@Test func setupFlow_oneEntry_routesIntentsToSetupAndUninstallOrchestrations() throws {
    try withTempHome { home, _, launchctl in
        var consultations = 0
        let flow = SetupFlow(makeEnvironment: {
            consultations += 1
            return env(home: home, launchctl: launchctl)
        })
        let installed = flow.run(SetupIntent(kind: .install, appearance: .robot))
        #expect(installed.exitCode == 0)
        #expect(installed.stdout == setupRobotHostlessLine + "\n")
        let removed = flow.run(SetupIntent(kind: .uninstall, appearance: .robot))
        #expect(removed.exitCode == 0)
        #expect(removed.stdout == uninstallRobotCompleteLine + "\n")
        #expect(consultations == 2)
    }
}

@Test func launchdDomain_agentPrintTarget_isGuiSession() {
    #expect(LaunchdDomain.gui(4242) == "gui/4242")
    #expect(LaunchdDomain.user(4242) == "user/4242")
    #expect(
        LaunchdDomain.agentPrintTarget(uid: 4242, label: SetupRun.launchAgentLabel)
            == "gui/4242/dev.rv.evaluate"
    )
    #expect(LaunchdDomain.bootoutOrder(uid: 4242) == ["user/4242", "gui/4242"])
    #expect(LaunchdDomain.bootstrapOrder(uid: 4242) == ["gui/4242", "user/4242"])
}

@Test func setupFlow_injectedUID_bakesGuiDomainForBootstrapAndBootout() throws {
    try withTempHome { home, layout, _ in
        let launchctl = DomainRecordingLaunchctl()
        var environment = env(home: home, launchctl: launchctl)
        environment.uid = { 4242 }
        let flow = SetupFlow(makeEnvironment: { environment })
        let installed = flow.run(SetupIntent(kind: .install, appearance: .robot))
        #expect(installed.exitCode == 0)
        #expect(launchctl.bootstrapDomains == ["gui/4242"])
        #expect(FileManager.default.fileExists(atPath: layout.launchAgent))
        let removed = flow.run(SetupIntent(kind: .uninstall, appearance: .robot))
        #expect(removed.exitCode == 0)
        #expect(launchctl.bootoutDomains == [
            "user/4242", "gui/4242",
            "user/4242", "gui/4242",
        ])
    }
}

private func claudeForeignSettings() -> String {
    """
    {
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              { "type": "command", "command": "other-guard evaluate", "timeout": 5 }
            ]
          }
        ]
      }
    }
    """
}

private func claudeSettingsObject(at path: String) throws -> [String: Any] {
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func claudePreToolUseEntries(_ settings: [String: Any]) throws -> [[String: Any]] {
    let hooks = try #require(settings["hooks"] as? [String: Any])
    return try #require(hooks["PreToolUse"] as? [[String: Any]])
}

private func posixMode(_ url: URL) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    let raw = attrs[.posixPermissions] as? NSNumber
    return (raw?.intValue ?? 0) & 0o777
}

private func claudeAdapterPath(_ layout: OwnedPaths) -> String {
    layout.claudeDirectory + "/hooks/rv-guard.py"
}

private func expectedClaudeHookCommand(
    rvPath: String = "/tmp/rv-bin/rv",
    layout: OwnedPaths
) -> String {
    claudeHookCommandText(rv: rvPath, adapter: claudeAdapterPath(layout))
}

@Test func setup_claudeOnly_mergesFingerprintAndPreservesForeignEntry() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let foreign = claudeForeignSettings()
        try foreign.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        let settings = try claudeSettingsObject(at: layout.claudeSettings)
        let entries = try claudePreToolUseEntries(settings)
        #expect(entries.count == 9)
        // Step 8: setup mutations are fail-closed (WIP owner boundary),
        // so the merge below may be absent. Record, don't crash.
        guard entries.count == 9 else { return }
        #expect(entries[0]["matcher"] as? String == "Bash")
        let foreignHooks = try #require(entries[0]["hooks"] as? [[String: Any]])
        #expect(foreignHooks.count == 1)
        guard foreignHooks.count == 1 else { return }
        #expect(foreignHooks[0]["command"] as? String == "other-guard evaluate")
        #expect(entries[1]["matcher"] as? String == "Bash")
        #expect(entries[2]["matcher"] as? String == "Read")
        #expect(entries[3]["matcher"] as? String == "Edit")
        #expect(entries[4]["matcher"] as? String == "Write")
        #expect(entries[5]["matcher"] as? String == "Grep")
        #expect(entries[6]["matcher"] as? String == "Glob")
        #expect(entries[7]["matcher"] as? String == "NotebookEdit")
        #expect(entries[8]["matcher"] as? String == "MultiEdit")
        let rvHooks = try #require(entries[1]["hooks"] as? [[String: Any]])
        #expect(rvHooks.count == 1)
        guard rvHooks.count == 1 else { return }
        let command = try #require(rvHooks[0]["command"] as? String)
        #expect(command == expectedClaudeHookCommand(layout: layout))
        #expect(command.contains("python3 "))
        #expect(command.contains(claudeAdapterPath(layout)))
        #expect(rvHooks[0]["timeout"] as? Int == 90)
        #expect(rvHooks[0]["timeout"] as? Int != 5)
    }
}

@Test func setup_claudeWritesExclusiveAdapterAndPython3Hook() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        let adapter = claudeAdapterPath(layout)
        #expect(FileManager.default.fileExists(atPath: adapter))
        let body = try String(contentsOfFile: adapter, encoding: .utf8)
        #expect(body == (try HostAdapterResources.load(for: .claude).rendered(rvPath: "/tmp/rv-bin/rv")))
        // Step 8B P2: host dialogs never authorize. No native-ask
        // machinery remains; a legacy `ask` blocks like a deny and the
        // human approves in RVOperatorUI before the agent retries.
        #expect(body.contains("RV_ASK_CONFIRM") == false)
        #expect(body.contains("osascript") == false)
        #expect(body.contains("hostAsk") == false)
        #expect(body.contains("host dialogs never authorize"))
        #expect(body.contains("permissionDecision\":\"ask\"") == false)
        let command = try #require(
            (try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
                .last?["hooks"] as? [[String: Any]])?.first?["command"] as? String
        )
        #expect(command == claudeHookCommandText(rv: "/tmp/rv-bin/rv", adapter: adapter))
        let timeout = try #require(
            (try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
                .last?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int
        )
        #expect(timeout == 90)
        #expect(timeout >= 60)

        let uninstall = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(uninstall.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: adapter) == false)
    }
}

@Test func setup_claudeStaleLegacyFingerprint_upgradesWithoutForce() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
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
        try stale.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied claude hook.") == false)
        let command = try #require(
            (try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
                .last?["hooks"] as? [[String: Any]])?.first?["command"] as? String
        )
        #expect(command == expectedClaudeHookCommand(layout: layout))
        #expect(command.contains("/old/rv") == false)
        let timeout = try #require(
            (try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
                .last?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int
        )
        #expect(timeout == 90)
        #expect(FileManager.default.fileExists(atPath: claudeAdapterPath(layout)))
    }
}

@Test func setup_claudeOccupiedForeignGuard_skipsWithoutForce() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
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
        try occupied.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied claude hook."))
        #expect(try String(contentsOfFile: layout.claudeSettings, encoding: .utf8) == occupied)
        #expect(FileManager.default.fileExists(atPath: claudeAdapterPath(layout)) == false)
    }
}

@Test func setup_claudeOccupiedWithoutForce_surfacesForceHint() throws {
    try withTempHome { home, layout, launchctl in
        let occupied = Data(
            """
            {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"python3 /opt/other/rv-guard.py","timeout":10}]}]}}
            """.utf8
        )
        let setupEnv = env(home: home, launchctl: launchctl)
        let files = FileOps(fileManager: .default)
        #expect(throws: SetupError.hostHookOccupiedNeedsForce(.claude)) {
            _ = try SetupRun.writeClaudeSettings(
                path: layout.claudeSettings,
                rvPath: setupEnv.rvPath,
                interpreter: "/usr/bin/python3",
                existingData: occupied,
                force: false,
                files: files
            )
        }
    }
}

@Test func setup_claudeForce_replacesFingerprintedHandlerOnly() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let foreign = claudeForeignSettings()
        try foreign.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
        let stale = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "other-guard evaluate", "timeout": 5 },
                  { "type": "command", "command": "/old/rv hook --host claude", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try stale.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), force: true)

        #expect(outcome.exitCode == 0)
        let entries = try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
        #expect(entries.count == 9)
        // Step 8: setup mutations are fail-closed (WIP owner boundary),
        // so the merge below may be absent. Record, don't crash.
        guard entries.count == 9 else { return }
        let shared = try #require(entries[0]["hooks"] as? [[String: Any]])
        #expect(shared.map { $0["command"] as? String } == ["other-guard evaluate"])
        #expect(entries[1]["matcher"] as? String == "Bash")
        #expect(entries[2]["matcher"] as? String == "Read")
        #expect(entries[3]["matcher"] as? String == "Edit")
        #expect(entries[4]["matcher"] as? String == "Write")
        #expect(entries[5]["matcher"] as? String == "Grep")
        #expect(entries[6]["matcher"] as? String == "Glob")
        #expect(entries[7]["matcher"] as? String == "NotebookEdit")
        #expect(entries[8]["matcher"] as? String == "MultiEdit")
        let command = try #require((entries[1]["hooks"] as? [[String: Any]])?.first?["command"] as? String)
        #expect(command == expectedClaudeHookCommand(layout: layout))
        #expect((entries[1]["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int == 90)
    }
}

@Test func uninstall_claudeRemovesFingerprintOnly() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let foreign = claudeForeignSettings()
        try foreign.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))

        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        let settings = try claudeSettingsObject(at: layout.claudeSettings)
        let entries = try claudePreToolUseEntries(settings)
        #expect(entries.count == 1)
        // Step 8: uninstall mutations are fail-closed (WIP owner
        // boundary). Record, don't crash.
        guard entries.count == 1 else { return }
        let foreignHooks = try #require(entries[0]["hooks"] as? [[String: Any]])
        #expect(foreignHooks.count == 1)
        guard foreignHooks.count == 1 else { return }
        #expect(foreignHooks[0]["command"] as? String == "other-guard evaluate")
        #expect(
            foreignHooks.contains { hook in
                (hook["command"] as? String)?.contains("hook --host claude") == true
            } == false
        )
        #expect(
            foreignHooks.contains { hook in
                (hook["command"] as? String)?.contains("rv-guard.py") == true
            } == false
        )
        #expect(FileManager.default.fileExists(atPath: claudeAdapterPath(layout)) == false)
    }
}

@Test func uninstall_claudeOccupiedFingerprint_stripsHandlerAndPreservesForeign() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let occupied = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "other-guard evaluate", "timeout": 5 },
                  { "type": "command", "command": "/old/rv hook --host claude", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try occupied.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)

        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        let settings = try claudeSettingsObject(at: layout.claudeSettings)
        let entries = try claudePreToolUseEntries(settings)
        #expect(entries.count == 1)
        // Step 8: uninstall mutations are fail-closed (WIP owner
        // boundary). Record, don't crash.
        guard entries.count == 1 else { return }
        let hooks = try #require(entries[0]["hooks"] as? [[String: Any]])
        #expect(hooks.map { $0["command"] as? String } == ["other-guard evaluate"])
    }
}

@Test func uninstall_claudeUnreadableOccupied_leavesBytes() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let garbage = Data([0xFF, 0x00, 0x41])
        try garbage.write(to: URL(fileURLWithPath: layout.claudeSettings))

        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: layout.claudeSettings)) == garbage)
    }
}

@Test func uninstall_claudeOccupiedSymlink_doesNotFollowOrReplace() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let target = home.appendingPathComponent("foreign-settings.json")
        try claudeForeignSettings().write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: layout.claudeSettings,
            withDestinationPath: target.path
        )

        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: layout.claudeSettings)
                == target.path
        )
        #expect(try String(contentsOf: target, encoding: .utf8) == claudeForeignSettings())
    }
}

@Test func setup_force_claudeOccupiedSymlink_doesNotFollowOrReplace() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let target = home.appendingPathComponent("foreign-settings.json")
        try claudeForeignSettings().write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: layout.claudeSettings,
            withDestinationPath: target.path
        )

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), force: true)

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("Skipped occupied claude hook."))
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: layout.claudeSettings)
                == target.path
        )
        #expect(try String(contentsOf: target, encoding: .utf8) == claudeForeignSettings())
        #expect(FileManager.default.fileExists(atPath: layout.claudeSettings + ".bak") == false)
    }
}

@Test func setup_claudeSettingsRewrite_preservesRestrictedPermissions() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        try claudeForeignSettings().write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: layout.claudeSettings
        )

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(try posixMode(URL(fileURLWithPath: layout.claudeSettings)) == 0o600)
        let command = try #require(
            (try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
                .last?["hooks"] as? [[String: Any]])?.first?["command"] as? String
        )
        #expect(command == expectedClaudeHookCommand(layout: layout))
        #expect(
            (try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
                .last?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int == 90
        )
    }
}

@Test func setup_claudeNewSettings_createsOwnerOnlyPermissions() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(try posixMode(URL(fileURLWithPath: layout.claudeSettings)) == 0o600)
    }
}

@Test func uninstall_claudeSettingsRewrite_preservesRestrictedPermissions() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.claudeDirectory,
            withIntermediateDirectories: true
        )
        let stale = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "other-guard evaluate", "timeout": 5 },
                  { "type": "command", "command": "/old/rv hook --host claude", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try stale.write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: layout.claudeSettings
        )

        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))

        #expect(outcome.exitCode == 0)
        #expect(try posixMode(URL(fileURLWithPath: layout.claudeSettings)) == 0o600)
        let entries = try claudePreToolUseEntries(try claudeSettingsObject(at: layout.claudeSettings))
        #expect(entries.count == 1)
        // Step 8: uninstall mutations are fail-closed (WIP owner
        // boundary). Record, don't crash.
        guard entries.count == 1 else { return }
        let hooks = try #require(entries[0]["hooks"] as? [[String: Any]])
        #expect(hooks.map { $0["command"] as? String } == ["other-guard evaluate"])
    }
}

@Test func fileOps_writeData_refusesSymbolicLink() throws {
    try withTempHome { home, _, _ in
        let target = home.appendingPathComponent("target.json")
        let link = home.appendingPathComponent("link.json")
        try Data("secret\n".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        let files = FileOps(fileManager: .default)

        #expect(throws: FileOpsError.symbolicLink) {
            try files.writeData(Data("{}".utf8), to: link.path)
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "secret\n")
    }
}

@Test func setup_doesNotMkdirClaudeOnlyToDetect() throws {
    try withTempHome { home, layout, launchctl in
        let bin = home.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let claude = bin.appendingPathComponent("claude")
        try "#!/bin/sh\n".write(to: claude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl, pathEntries: [bin.path]))

        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.claudeSettings))
        #expect(FileManager.default.fileExists(atPath: layout.claudeDirectory))
    }
}

@Test func uninstall_removesTheAuditForwardLaunchAgent() throws {
    // `rv audit forward --install` writes this agent; "remove everything rv
    // owns" must include it.
    try withTempHome { home, layout, launchctl in
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        try FileManager.default.createDirectory(
            atPath: (layout.auditForwardLaunchAgent as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try "<plist/>".write(toFile: layout.auditForwardLaunchAgent, atomically: true, encoding: .utf8)
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl))
        #expect(outcome.exitCode == 0)
        #expect(FileManager.default.fileExists(atPath: layout.auditForwardLaunchAgent) == false)
        #expect(launchctl.bootouts.contains(AuditForwardInstall.label))
    }
}
