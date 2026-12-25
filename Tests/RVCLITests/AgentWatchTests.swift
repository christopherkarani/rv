import Foundation
import Testing
import RVDomain
import RVPresentation
@testable import RVCLI

@Suite struct AgentWatchTests {
    private func files() -> FileOps { FileOps(fileManager: .default) }

    @Test func plistRunsBackgroundSetupOnAgentFoldersThrottled() throws {
        try withTempHome { home, layout, _ in
            let paths = AgentWatch.watchedPaths(layout: layout, includeHome: true)
            let plist = AgentWatch.plist(rvPath: layout.localRv, paths: paths)
            #expect(plist.contains("<string>dev.rv.agent-watch</string>"))
            #expect(plist.contains("<string>setup</string>\n\t\t<string>--background</string>"))
            #expect(plist.contains("--force") == false)
            #expect(plist.contains("<string>\(layout.claudeDirectory)</string>"))
            #expect(plist.contains("<string>\(layout.claudeSettings)</string>"))
            #expect(AgentWatch.throttleSeconds >= 10)
            #expect(plist.contains("<integer>\(AgentWatch.throttleSeconds)</integer>"))
            let decoded = try PropertyListSerialization.propertyList(from: Data(plist.utf8), format: nil) as? [String: Any]
            #expect((decoded?["WatchPaths"] as? [String])?.count == paths.count)
        }
    }

    @Test func systemdUnitsWatchWithoutHomeAndNeverForce() throws {
        try withTempHome { _, layout, _ in
            let units = AgentWatch.units(
                rvPath: layout.localRv, paths: AgentWatch.watchedPaths(layout: layout, includeHome: false))
            #expect(units.path.contains("PathChanged=\(layout.codexDirectory)\n"))
            #expect(units.path.contains("PathChanged=\(layout.home.rawValue)\n") == false)
            #expect(units.service.contains("ExecStart=\(layout.localRv) setup --background\n"))
            #expect(units.service.contains("--force") == false)
        }
    }

    @Test func backgroundGuardsANewAgentAndLeavesANoteShownOnce() throws {
        try withTempHome { home, layout, launchctl in
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            _ = SetupRun.setup(env(home: home, launchctl: launchctl))
            try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
            var environment = env(home: home, launchctl: launchctl)
            environment.serviceAnswersNow = { true }
            environment.serviceAnswers = { Issue.record("background never restarts rvd"); return false }
            let outcome = SetupRun.background(environment)
            #expect(outcome == SetupOutcome(stdout: "", exitCode: 0))
            #expect(FileManager.default.fileExists(atPath: layout.piExtension))
            #expect(AgentWatch.Note.take(layout: layout, files: files()) == ["Now guarding Pi"])
            #expect(AgentWatch.Note.take(layout: layout, files: files()).isEmpty)
        }
    }

    @Test func backgroundPutsBackALostHook() throws {
        try withTempHome { home, layout, launchctl in
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            _ = SetupRun.setup(env(home: home, launchctl: launchctl))
            try FileManager.default.removeItem(atPath: layout.grokHook)
            // No keeper on this machine: the watch is the one that heals.
            for path in [SetupRun.keeperLaunchAgent(layout)] + SetupRun.keeperSystemdUnits(layout) {
                try? FileManager.default.removeItem(atPath: path)
            }
            var environment = env(home: home, launchctl: launchctl)
            environment.serviceAnswersNow = { true }
            _ = SetupRun.background(environment)
            #expect(FileManager.default.fileExists(atPath: layout.grokHook))
            #expect(AgentWatch.Note.take(layout: layout, files: files()) == ["Put back Grok's hook"])
        }
    }

    @Test func withTheKeeperALostHookIsTheKeepersToPutBack() throws {
        try withTempHome { home, layout, launchctl in
            try FileManager.default.createDirectory(atPath: layout.grokDirectory, withIntermediateDirectories: true)
            _ = SetupRun.setup(env(home: home, launchctl: launchctl))
            try FileManager.default.removeItem(atPath: layout.grokHook)
            let keeper = SetupRun.keeperLaunchAgent(layout)
            try FileManager.default.createDirectory(
                atPath: (keeper as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: keeper) == false {
                try "<plist/>".write(toFile: keeper, atomically: true, encoding: .utf8)
            }
            var environment = env(home: home, launchctl: launchctl)
            var asked = false
            environment.serviceAnswersNow = { asked = true; return true }
            _ = SetupRun.background(environment)
            #expect(asked == false, "the watch must not even ask rvd")
            #expect(FileManager.default.fileExists(atPath: layout.grokHook) == false)
            #expect(AgentWatch.Note.take(layout: layout, files: files()).isEmpty)
        }
    }

    @Test func backgroundNeverReplacesAnotherToolsHookOrAnAgentTurnedOff() throws {
        try withTempHome { home, layout, launchctl in
            try FileManager.default.createDirectory(atPath: layout.grokDirectory + "/hooks", withIntermediateDirectories: true)
            let foreign = "{\"hooks\":[]}\n"
            try foreign.write(toFile: layout.grokHook, atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: layout.configDirectory, withIntermediateDirectories: true)
            try "{\"guard\":{\"hosts\":{\"pi\":\"off\"}}}\n".write(
                toFile: layout.configDirectory + "/config.json", atomically: true, encoding: .utf8)
            var environment = env(home: home, launchctl: launchctl)
            environment.managedEnforce = { _ in false }
            environment.serviceAnswersNow = { true }
            _ = SetupRun.background(environment)
            #expect(try String(contentsOfFile: layout.grokHook, encoding: .utf8) == foreign)
            #expect(FileManager.default.fileExists(atPath: layout.piExtension) == false)
            #expect(AgentWatch.Note.take(layout: layout, files: files()).isEmpty)
        }
    }

    @Test func backgroundWithRvdSilentChangesNothingAndLeavesAProblem() throws {
        try withTempHome { home, layout, launchctl in
            try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
            var environment = env(home: home, launchctl: launchctl)
            environment.serviceAnswersNow = { false }
            let outcome = SetupRun.background(environment)
            #expect(outcome.exitCode != 0)
            #expect(outcome.stdout.isEmpty && outcome.stderr.isEmpty)
            #expect(FileManager.default.fileExists(atPath: layout.piExtension) == false)
            #expect(AgentWatch.Note.read(layout: layout, files: files())?.problem != nil)
            // Doctor shows it: nothing else does.
            let shown = try #require(DoctorRun.agentWatchProblem(paths: layout, fileManager: .default))
            #expect(shown.id == "agent-watch" && shown.severity == .warn && shown.fix == "rv setup")
            #expect(shown.summary == "rvd wasn't answering, so a new agent waits for rv setup")
        }
    }

    /// A problem that is over goes: nothing waits any more, or the person
    /// ran setup.
    @Test func aProblemThatIsOverIsForgotten() throws {
        try withTempHome { home, layout, launchctl in
            var environment = env(home: home, launchctl: launchctl)
            environment.watchesAgents = true
            for run in [{ _ = SetupRun.background($0) }, { _ = SetupRun.setup($0) }] as [(SetupEnvironment) -> Void] {
                AgentWatch.Note.record(changes: ["Now guarding Pi"], problem: "it broke", layout: layout, files: files())
                run(environment)
                #expect(DoctorRun.agentWatchProblem(paths: layout, fileManager: .default) == nil)
                #expect(AgentWatch.Note.take(layout: layout, files: files()).isEmpty == false, "what changed is still to be shown")
            }
        }
    }

    @Test func setupInstallsTheWatchAndUninstallRemovesIt() throws {
        try withTempHome { home, layout, launchctl in
            var environment = env(home: home, launchctl: launchctl)
            environment.watchesAgents = true
            #expect(SetupRun.setup(environment).exitCode == 0)
            #expect(FileManager.default.fileExists(atPath: AgentWatch.plistPath(layout: layout)))
            #expect(SetupRun.uninstall(environment).exitCode == 0)
            #expect(FileManager.default.fileExists(atPath: AgentWatch.plistPath(layout: layout)) == false)
        }
    }
}
