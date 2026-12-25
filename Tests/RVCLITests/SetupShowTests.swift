import Foundation
import Testing
import RVAnalytics
import RVDomain
import RVPresentation
import RVTheme
@testable import RVCLI

/// The approved install mockup's screens (Chris, 2026-12-11), with motion
/// off: the same words arrive as finished lines.
private func lines(_ text: String) -> [String] {
    text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
}

/// `[12ms]` and the like vary run to run.
private func untimed(_ text: String) -> String {
    text.replacingOccurrences(of: #" \[[0-9.]+(ms|s)\]"#, with: "", options: .regularExpression)
}

@Test func setup_pretty_freshInstall_noAgents_saysReadyAndOneNextStep() throws {
    try withTempHome { home, layout, launchctl in
        var environment = env(home: home, launchctl: launchctl)
        environment.proof = { .stopped() }
        let outcome = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(outcome.exitCode == 0)
        // Bold pass B1/B14: the real stop card, the steps folded into one
        // verdict line (in a pipe they stay and the verdict follows), one
        // next step.
        #expect(untimed(outcome.stdout) == """
            ✓ rvd is answering
            ✓ No agents on \(SetupScreenWords.machine) yet
              rv guards Claude, Codex, Cursor and 7 more as soon as you install one
            Proving it. The installer asks, the way an agent would:

              stopped  rm -rf ~
              rv stops it before it runs
              stopped before it ran · nothing was touched
            ✓ rv is ready  3 steps
              stopped a test rm -rf ~, before it ran

            > Start an agent in its own box: rv claude

            """)
        #expect(outcome.stdout.contains("\u{001B}") == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokDirectory) == false)
    }
}

@Test func setup_pretty_freshInstall_guardsAgentsTestsAStopAndNamesNextSteps() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        var environment = env(home: home, launchctl: launchctl)
        environment.proof = { .stopped() }
        let outcome = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(outcome.exitCode == 0)
        #expect(untimed(outcome.stdout) == """
            ✓ rvd is answering
            ✓ Guarding 2 agents       Grok · Pi
            Proving it. The installer asks, the way an agent would:

              stopped  rm -rf ~
              rv stops it before it runs
              stopped before it ran · nothing was touched
            ✓ rv is guarding \(SetupScreenWords.machine)  3 steps
              2 agents · stopped a test rm -rf ~, before it ran

            ◐ Grok asks once: in Grok, type /hooks and reload rv's hook

            > Start an agent in its own box: rv claude

            """)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook))
    }
}

/// Build 25 over an install already wired: "Codex asks once" showed though
/// the hook on disk had not changed. An agent asks again only for a hook
/// that is new or changed.
@Test func setup_pretty_freshInstallOverAWiredHook_asksNothingAgain() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        var environment = env(home: home, launchctl: launchctl)
        environment.proof = { .stopped() }
        let first = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(first.stdout.contains("Grok asks once"))
        let again = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(again.exitCode == 0)
        #expect(again.stdout.contains("Grok asks once") == false, "\(again.stdout)")
    }
}

@Test func setup_pretty_rvdNeverAnswers_exits75AndWritesNoHook() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        var environment = env(home: home, launchctl: launchctl)
        environment.serviceAnswers = { false }
        environment.rvdLogTail = { "socket ~/.rv/rvd.sock is in use" }
        nonisolated(unsafe) var proofRan = false
        environment.proof = { proofRan = true; return .stopped() }
        let outcome = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(outcome.exitCode == 75)
        #expect(untimed(outcome.stdout) == """
            ✕ rvd didn't answer in 10s
              Your agents are untouched: rv didn't change their settings.
              rvd said: socket ~/.rv/rvd.sock is in use

            > Find out why and fix it: rv doctor

            """)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false, "no hook without an answering rvd")
        #expect(proofRan == false)
        #expect(FileManager.default.fileExists(atPath: GuardedAgents.path(layout: layout)) == false)
    }
}

@Test func setup_pretty_upgrade_onlyTheNewRvdsAnswerCounts() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        var environment = env(home: home, launchctl: launchctl)
        environment.serviceAnswers = { true }
        environment.currentRvdAnswers = { false }
        let outcome = SetupRun.setup(
            environment, appearance: .pretty(colorOffPalette), ceremonyKind: .upgrade(from: "0.2.0"))
        #expect(outcome.exitCode == 75)
        #expect(outcome.stdout.hasPrefix("✕ rvd \(ProductVersion.semver) didn't answer in 10s\n"))
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

@Test func setup_pretty_upgrade_saysEverythingCarriedOverAndWhatsNew() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        var environment = env(home: home, launchctl: launchctl)
        environment.proof = { .stopped() }
        let outcome = SetupRun.setup(
            environment, appearance: .pretty(colorOffPalette), ceremonyKind: .upgrade(from: "0.2.0"))
        let version = ProductVersion.semver
        #expect(outcome.exitCode == 0)
        #expect(untimed(outcome.stdout) == """
            ✓ rvd \(version) is answering
            ✓ Everything carried over
              1 agent
            ✓ Stopped a test rm -rf ~ before it ran

            ◆ rv \(version) is guarding \(SetupScreenWords.machine)

            > What's new: rykanv.com/changelog#\(version)

            """)
    }
}

/// 0.4.0 has one posture: an upgrade over a stored watch mode moves it and
/// says so in one amber line, with the one way to loosen rv under it.
@Test func setup_pretty_upgradeOverWatchMode_movesItAndSaysSoOnce() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        let config = URL(fileURLWithPath: layout.configDirectory).appendingPathComponent("config.json")
        try Data(#"{"guard":{"mode":"observe"}}"#.utf8).write(to: config)
        var environment = env(home: home, launchctl: launchctl)
        environment.managedEnforce = { _ in false }
        environment.proof = { .stopped() }
        let outcome = SetupRun.setup(
            environment, appearance: .pretty(colorOffPalette), ceremonyKind: .upgrade(from: "0.3.1"))
        let version = ProductVersion.semver
        #expect(outcome.exitCode == 0)
        #expect(untimed(outcome.stdout) == """
            ✓ rvd \(version) is answering
            ✓ Everything carried over
              1 agent
            ✓ Stopped a test rm -rf ~ before it ran

            ◆ rv \(version) is guarding \(SetupScreenWords.machine)

            ◐ Watch mode is gone. rv now stops only what can't be taken back.
              To loosen rv for a while: rv pause 10m, 30m or 1h

            > What's new: rykanv.com/changelog#\(version)

            """)
        #expect(outcome.stderr.contains("Watch mode is gone") == false, "said once, on the screen")
        #expect(GuardConfig(jsonData: try Data(contentsOf: config)).mode == nil)
    }
}

@Test func setup_pretty_checkWithNothingToChange_isOneVerdictLine() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        let second = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        #expect(second.exitCode == 0)
        #expect(untimed(second.stdout) == "✓ Nothing to change. rv is guarding 1 agent\n")
    }
}

@Test func setup_pretty_check_putsBackALostHookAndSaysWhy() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        try FileManager.default.removeItem(atPath: layout.grokHook)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        #expect(outcome.exitCode == 0)
        #expect(untimed(outcome.stdout) == """
            ✓ Checked rvd and 1 agent
            ✓ Put back Grok's hook
              ~/.grok/hooks/rv.json was deleted

            ◆ rv is guarding \(SetupScreenWords.machine)
            > Every agent: rv setup --details

            ◐ Grok asks once: in Grok, type /hooks and reload rv's hook

            """)
    }
}

@Test func setup_pretty_check_putsBackClaudesHookLostFromARewrittenSettingsFile() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.claudeDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        try "{}\n".write(toFile: layout.claudeSettings, atomically: true, encoding: .utf8)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        let shown = lines(untimed(outcome.stdout))
        #expect(shown.contains("✓ Put back Claude's hook"))
        #expect(shown.contains { $0.hasPrefix("  ~/.claude/settings.json was rewritten today at ") && $0.hasSuffix(" and lost it") })
    }
}

@Test func setup_pretty_check_neverPutsBackAHookTheOwnerTurnedOff() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        try FileManager.default.removeItem(atPath: layout.grokHook)
        try "{\"guard\":{\"hosts\":{\"grok\":\"off\"}}}\n".write(
            toFile: layout.configDirectory + "/config.json", atomically: true, encoding: .utf8)
        var environment = env(home: home, launchctl: launchctl)
        environment.managedEnforce = { _ in false }
        let outcome = SetupRun.setup(environment, appearance: .pretty(colorOffPalette))
        #expect(outcome.stdout.contains("Put back") == false)
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

@Test func setup_pretty_check_namesANewAgent_neverOneTurnedOff() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl))
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        #expect(lines(untimed(outcome.stdout)).contains("✓ New agent: Pi, now guarded"))
        #expect(outcome.stdout.contains("Put back") == false)
    }
}

@Test func setup_pretty_occupiedHook_isNeverReplaced_andTheVerdictSaysPartial() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory + "/hooks", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        let foreign = "{\"hooks\":[]}\n"
        try foreign.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        #expect(outcome.exitCode == 0)
        let shown = lines(untimed(outcome.stdout))
        #expect(shown.contains("◐ Grok: another tool owns its hook"))
        #expect(shown.contains("  Replace it with rv's: rv setup --force"))
        #expect(shown.contains("◆ rv is guarding 1 of 2 agents"))
        #expect(try String(contentsOfFile: layout.grokHook, encoding: .utf8) == foreign)
    }
}

@Test func setup_pretty_testStopLetThrough_failsClosedWithNoVerdict() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        var environment = env(home: home, launchctl: launchctl)
        environment.proof = { .letThrough }
        let outcome = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(outcome.exitCode != 0)
        #expect(outcome.stdout.contains("✕ rv let a test rm -rf ~ through"))
        #expect(outcome.stdout.contains("> rv doctor"))
        #expect(outcome.stdout.contains("◆") == false, "no verdict when the stop failed")
    }
}

@Test func setup_pretty_testStopNoAnswer_isWatchedNotFatal() throws {
    try withTempHome { home, layout, launchctl in
        var environment = env(home: home, launchctl: launchctl)
        environment.proof = { .noAnswer }
        let outcome = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(outcome.exitCode == 0)
        #expect(lines(outcome.stdout).contains("◐ Couldn't run the test stop"))
        #expect(lines(outcome.stdout).contains("✓ rv is ready"))
    }
}

@Test func setup_proofOutcome_onlyADenyIsAStop() {
    #expect(SetupProof.outcome(.allow) == .letThrough)
    #expect(SetupProof.outcome(.indeterminate(.corePacksUnavailable)) == .noAnswer)
}

@Test func setup_rollback_isQuietAndKeepsTheExitCode() throws {
    try withTempHome { home, layout, launchctl in
        var environment = env(home: home, launchctl: launchctl)
        #expect(SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .rollback)
            == SetupOutcome(stdout: "", exitCode: 0))
        environment.serviceAnswers = { false }
        let failed = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .rollback)
        #expect(failed.exitCode == 75)
        #expect(failed.stdout.isEmpty)
    }
}

@Test func setup_details_listsEveryAgent_installedFirst() {
    let text = SetupDetails.text(
        rows: [(.claude, .guarded), (.cursor, .otherTool), (.pi, .off), (.grok, .notInstalled)],
        ink: Ink(colorOffPalette))
    #expect(text == """
        ✓ Claude  guarded
        ◐ Cursor  another tool owns its hook · rv setup --force
          Pi      off: you turned rv off for it
          Grok    not installed

        """)
}

@Test func setup_installEnvironment_namesEveryHandOff() {
    #expect(SetupCeremonyKind.fromInstallEnvironment(environment: ["RV_FROM_INSTALL": "1"]) == .install)
    #expect(SetupCeremonyKind.fromInstallEnvironment(
        environment: ["RV_FROM_INSTALL": "upgrade", "RV_INSTALL_FROM_VERSION": "0.3.0"]) == .upgrade(from: "0.3.0"))
    #expect(SetupCeremonyKind.fromInstallEnvironment(environment: ["RV_FROM_INSTALL": "repair"]) == .repair)
    #expect(SetupCeremonyKind.fromInstallEnvironment(environment: ["RV_FROM_INSTALL": "rollback"]) == .rollback)
    #expect(SetupCeremonyKind.fromInstallEnvironment(environment: [:]) == .setup)
    let now = Date(timeIntervalSince1970: 1_000_000)
    #expect(InstallStart.fromEnvironment(["RV_INSTALL_STARTED_AT": "999994.5"], now: now)
        == Date(timeIntervalSince1970: 999_994.5))
    #expect(InstallStart.fromEnvironment(["RV_INSTALL_STARTED_AT": "soon"], now: now) == nil)
    #expect(InstallStart.fromEnvironment(["RV_INSTALL_STARTED_AT": "1000100"], now: now) == nil)
}

@Test func setup_rvdLogTail_dropsTheTimestamp() {
    #expect(RvdLogTail.clean("2026-12-11T00:00:00Z socket ~/.rv/rvd.sock is in use") == "socket ~/.rv/rvd.sock is in use")
    #expect(RvdLogTail.clean("   ") == nil)
}

/// The tail is the last 4096 bytes, which can start inside a character.
@Test func setup_rvdLogTail_readsPastACutCharacter() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rv-tail-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: file) }
    for pad in 0..<3 {
        let text = String(repeating: "x", count: pad) + String(repeating: "…", count: 2000) + "\nsocket is in use\n"
        try Data(text.utf8).write(to: file)
        #expect(RvdLogTail.last(path: file.path) == "socket is in use")
    }
}

@Test func setup_robot_wiredIsOneCompleteLine() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory,
            withIntermediateDirectories: true
        )
        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .robot)
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout == setupRobotCompleteLine + "\n")
        #expect(outcome.stdout.contains("◦") == false)
        #expect(outcome.stdout.contains("•") == false)
    }
}

@Test func setup_robot_twoOccupied_isExactlyOneLine_andHelpAgrees() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: (layout.piExtension as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        try "{\"hooks\":[]}\n".write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
        try "{}\n".write(toFile: layout.piExtension, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .robot)

        #expect(outcome.exitCode == 0)
        let lines = outcome.stdout.split(separator: "\n")
        #expect(lines.count == 1)
        #expect(lines.first == "Skipped occupied grok hook., Skipped occupied pi hook.")

    }
}

@Test func setup_robot_wiredWithSkips_isStillOneLine() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory + "/hooks",
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
        try "{\"hooks\":[]}\n".write(toFile: layout.grokHook, atomically: true, encoding: .utf8)

        let outcome = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .robot)

        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.split(separator: "\n").count == 1)
        #expect(outcome.stdout == setupRobotCompleteLine + ", Skipped occupied grok hook.\n")
    }
}

@Test func setup_ceremonyKind_fromInstallEnv() {
    #expect(SetupCeremonyKind.fromInstallEnvironment(environment: ["RV_FROM_INSTALL": "1"]) == .install)
    #expect(SetupCeremonyKind.fromInstallEnvironment(environment: [:]) == .setup)
}

@Test func setupHelp_jsonAndRobotAreOneJSONDocument() {
    #expect(Setup.helpText().contains("Robot JSON") == false)
    // The short page leaves the flags to `rv setup --help --all`.
    let help = HelpDispatch.text(.setup, palette: colorOffPalette, all: true)
    #expect(help.contains("Robot JSON") == false)
    #expect(help.contains("One rv.setup.v1 JSON document (same as --robot)"))
}

@Test func uninstall_pretty_stepsThenAnHonestLastLine() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        _ = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .robot)
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        #expect(outcome.exitCode == 0)
        // What setup leaves in ~/.config/rv varies with what main writes
        // there; the kept table (if any) has its own tests. Compare the rest.
        // Bold pass B5: everything comes back newest first, rv looks
        // again, and the verdict says what it found.
        let shown = lines(withoutKeptTable(untimed(outcome.stdout)))
        let taking = try #require(shown.firstIndex { $0.hasPrefix("  Taking back ") && $0.hasSuffix(", newest first") })
        let agents = try #require(shown.firstIndex(of: "  ✓ 1 agent                 Grok"), "\(shown)")
        let looked = try #require(shown.firstIndex(of: "  ✓ Looked again            nothing of rv is running or wired in"), "\(shown)")
        let verdict = try #require(shown.firstIndex { $0.hasPrefix("  ✓ rv is off \(SetupScreenWords.machine)") }, "\(shown)")
        #expect(taking < agents && agents < looked && looked < verdict)
        #expect(Array(shown.suffix(3)) == [
            "  Your agents run unguarded now.",
            "> Come back as you were: curl -fsSL rykanv.com/install | sh",
            "",
        ], "\(shown)")
        #expect(outcome.stdout.contains("◆") == false, "leaving is not celebrated")
        #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
    }
}

@Test func uninstall_pretty_occupiedHookIsLeftAlone() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory + "/hooks", withIntermediateDirectories: true)
        let foreign = "{\"hooks\":[]}\n"
        try foreign.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        #expect(outcome.exitCode == 0)
        #expect(lines(untimed(outcome.stdout)).contains("  ✓ No agent had rv's hook"))
        #expect(try String(contentsOfFile: layout.grokHook, encoding: .utf8) == foreign)
    }
}

@Test func uninstall_pretty_keptTableAndNoMeansKeep() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.configDirectory + "/undo", withIntermediateDirectories: true)
        try String(repeating: "x", count: 2048).write(
            toFile: layout.configDirectory + "/undo/snap", atomically: true, encoding: .utf8)
        let outcome = SetupRun.uninstall(
            env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette), askDelete: { false })
        #expect(outcome.exitCode == 0)
        let shown = lines(untimed(outcome.stdout))
        #expect(shown.contains { $0.hasPrefix("  Kept, in case you come back") && $0.hasSuffix("2.0 KB") }, "\(shown)")
        #expect(shown.contains { $0.hasPrefix("  undo 2.0 KB") }, "\(shown)")
        #expect(FileManager.default.fileExists(atPath: layout.configDirectory + "/undo/snap"))
        #expect(shown.contains("  Your agents run unguarded now."))
    }
}

/// Coming back after a plain uninstall (bold pass B12): what was kept is
/// found first, the test stop is one line, the verdict says welcome back,
/// and the note is gone once the install worked.
@Test func setup_pretty_freshInstall_afterAPlainUninstall_welcomesBack() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: layout.configDirectory, withIntermediateDirectories: true)
        LeftNote.write(
            LeftNote(leftAt: Date().addingTimeInterval(-9 * 86_400), version: "0.4.0", mcpServers: 0, mcpApps: 0,
                     kept: "12 keys · undo · rules and log"),
            configDirectory: layout.configDirectory)
        var environment = env(home: home, launchctl: launchctl)
        environment.proof = { .stopped(ms: 3) }
        let outcome = SetupRun.setup(environment, appearance: .pretty(colorOffPalette), ceremonyKind: .install)
        #expect(outcome.exitCode == 0)
        let shown = lines(untimed(outcome.stdout))
        #expect(shown.contains { $0.hasPrefix("✓ Found what you kept") && $0.hasSuffix("you left 9 days ago") }, "\(shown)")
        #expect(shown.contains("    12 keys · undo · rules and log"), "\(shown)")
        #expect(shown.contains { $0.hasPrefix("✓ Test stop") && $0.hasSuffix("rm -rf ~ stopped in 3 ms") }, "\(shown)")
        #expect(shown.contains("✓ Welcome back. rv is guarding \(SetupScreenWords.machine)  4 steps"), "\(shown)")
        #expect(shown.contains("  12 keys · undo · rules and log, as you left them"), "\(shown)")
        #expect(shown.contains { $0.contains("Proving it") } == false, "\(shown)")
        #expect(LeftNote.read(configDirectory: layout.configDirectory) == nil)
    }
}

@Test func uninstall_pretty_keptNoteSaysWhatStayed() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.configDirectory + "/undo", withIntermediateDirectories: true)
        try "x".write(toFile: layout.configDirectory + "/undo/snap", atomically: true, encoding: .utf8)
        _ = SetupRun.uninstall(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette), askDelete: { false })
        #expect(LeftNote.read(configDirectory: layout.configDirectory)?.kept?.hasPrefix("undo") == true)
    }
}

@Test func uninstall_pretty_yesDeletesWhatTheTableListed() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(atPath: layout.configDirectory + "/undo", withIntermediateDirectories: true)
        try "x".write(toFile: layout.configDirectory + "/undo/snap", atomically: true, encoding: .utf8)
        let outcome = SetupRun.uninstall(
            env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette), askDelete: { true })
        #expect(outcome.exitCode == 0)
        let shown = lines(untimed(outcome.stdout))
        #expect(shown.contains { $0.hasPrefix("  ✓ Deleted undo") && $0.contains("freed") }, "\(shown)")
        #expect(shown.contains("  Your agents run unguarded now."))
        #expect(shown.contains("> Come back any time: curl -fsSL rykanv.com/install | sh"), "\(shown)")
        #expect(outcome.stdout.contains("as you were") == false)
        #expect(FileManager.default.fileExists(atPath: layout.configDirectory) == false)
    }
}

@Test func uninstall_takesOutOnlyTheInstallersPathLine() throws {
    try withTempHome { home, layout, launchctl in
        let zshrc = home.appendingPathComponent(".zshrc").path
        try "alias ll='ls -l'\nexport PATH=\"$HOME/.local/bin:$PATH\" # added by rv installer\nexport EDITOR=vi\n"
            .write(toFile: zshrc, atomically: true, encoding: .utf8)
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl), appearance: .pretty(colorOffPalette))
        #expect(outcome.exitCode == 0)
        #expect(try String(contentsOfFile: zshrc, encoding: .utf8) == "alias ll='ls -l'\nexport EDITOR=vi\n")
        #expect(lines(untimed(outcome.stdout)).contains("  ✓ 1 line                  the PATH line in ~/.zshrc"), "\(outcome.stdout)")
    }
}

/// The judge weights are most of what stays: a row of their own, not size
/// under "rules and log".
@Test func uninstall_kept_namesTheJudgeWeights() throws {
    try withTempHome { _, layout, _ in
        try FileManager.default.createDirectory(atPath: layout.modelsDirectory, withIntermediateDirectories: true)
        try Data(count: 5000).write(to: URL(fileURLWithPath: layout.modelsDirectory + "/weights.bin"))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: layout.configDirectory + "/config.json"))
        let kept = UninstallKept.measure(
            configDirectory: layout.configDirectory, otherDirectories: [], storedSecrets: 0, keyStore: "",
            files: FileOps(fileManager: .default))
        #expect(kept.rows.map(\.label) == ["judge weights", "rules and log"])
        #expect((kept.rows.first?.bytes ?? 0) >= 5000)
        #expect((kept.rows.last?.bytes ?? .max) < 5000)
    }
}

@Test func uninstall_keptSizes_readAsPeopleSayThem() {
    #expect(UninstallKept.size(512) == "512 bytes")
    #expect(UninstallKept.size(38_000_000) == "38 MB")
    #expect(UninstallKept.size(1_200_000_000) == "1.2 GB")
    #expect(UninstallKept(rows: [.init(label: "keys", detail: "", bytes: nil), .init(label: "undo", detail: "", bytes: 1)]).names
        == "keys and undo")
}

@Test func uninstall_robot_alreadyCleanIsOneLine() throws {
    try withTempHome { home, _, launchctl in
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl), appearance: .robot)
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout == uninstallRobotAlreadyCleanLine + "\n")
    }
}

@Test func uninstall_robot_afterSetupIsCompleteLine() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory,
            withIntermediateDirectories: true
        )
        _ = SetupRun.setup(env(home: home, launchctl: launchctl), appearance: .robot)
        let outcome = SetupRun.uninstall(env(home: home, launchctl: launchctl), appearance: .robot)
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout == uninstallRobotCompleteLine + "\n")
    }
}

@Test func setupFlow_prettyInstall_rendersCeremonyThroughDoorWithInjectedFactory() throws {
    try withTempHome { home, layout, launchctl in
        try FileManager.default.createDirectory(
            atPath: layout.grokDirectory,
            withIntermediateDirectories: true
        )
        var environment = env(home: home, launchctl: launchctl)
        environment.uid = { 4242 }
        let flow = SetupFlow(makeEnvironment: { environment })
        let outcome = flow.run(
            SetupIntent(
                kind: .install,
                appearance: .pretty(colorOffPalette),
                animate: false
            )
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout.contains("✓ New agent: Grok, now guarded"))
        #expect(launchctl.bootstraps.isEmpty == false)
    }
}

/// The output with its `Kept, in case you come back:` block (and the blank
/// line after it) taken out.
private func withoutKeptTable(_ text: String) -> String {
    var out: [Substring] = []
    var skipping = false
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("  Kept, in case you come back") { skipping = true; continue }
        if skipping {
            if line.isEmpty { skipping = false }
            continue
        }
        out.append(line)
    }
    return out.joined(separator: "\n")
}
