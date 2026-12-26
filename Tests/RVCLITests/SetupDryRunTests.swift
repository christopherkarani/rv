import Foundation
import Testing
import RVDomain
@testable import RVCLI
import ArgumentParser

@Suite("rv setup --dry-run")
struct SetupDryRunTests {
    private func snapshot(_ paths: OwnedPaths, claude: HostAdapterInstallation, cursor: HostAdapterInstallation) -> HostAdapterInstallationSnapshot {
        func missing(_ host: HookHost) -> HostAdapterInstallation { .missing(paths.hostAdapter(for: host)) }
        return HostAdapterInstallationSnapshot(
            grok: missing(.grok), pi: missing(.pi), openCode: missing(.opencode), claude: claude,
            openClaw: missing(.openclaw), hermes: missing(.hermes), codex: missing(.codex), cursor: cursor,
            antigravity: missing(.antigravity), muse: missing(.muse))
    }

    private func text(
        _ snapshot: HostAdapterInstallationSnapshot, _ paths: OwnedPaths, force: Bool = false, observe: Bool = false,
        rvd: Bool = true, managesService: Bool = true, off: Set<HookHost> = [], missing: Set<String> = []
    ) -> String {
        SetupDryRun.text(
            snapshot: snapshot,
            plan: SetupWorkPlanBuilder.make(
                installations: snapshot, layout: paths, force: force, rvdIsExecutable: rvd, offHosts: off,
                missingInterpreters: missing),
            paths: paths, rvdPath: paths.localRvd, managesService: managesService, force: force, observe: observe)
    }

    /// What setup leaves alone, the dry run must not say it writes.
    @Test func saysWhatSetupWouldNotWrite() throws {
        let home = try isolatedHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let paths = OwnedPaths(home: home)
        let both = snapshot(
            paths, claude: .absentFile(paths.hostAdapter(for: .claude)), cursor: .absentFile(paths.hostAdapter(for: .cursor)))
        let off = text(both, paths, off: [.cursor])
        #expect(off.contains("Cursor        skip     you turned rv off for it"), "\(off)")
        #expect(off.contains("● Claude        write"))
        let interpreter = try #require(AdapterRuntime.interpreter(for: .claude))
        #expect(text(both, paths, missing: [interpreter]).contains("Claude        skip     its hook needs \(interpreter)"))
        // No rvd: setup stops before it touches an agent.
        let stopped = text(both, paths, rvd: false)
        #expect(stopped.contains("Claude        skip     left as it is; rvd comes first"), "\(stopped)")
        #expect(stopped.contains("write    ") == false)
        #expect(stopped.contains("rvd is not at ~/.local/bin/rvd; setup stops there"))
        #expect(stopped.hasSuffix("rv doctor\n"))
        // A HOME that isn't this machine's own wires the agents anyway.
        let isolated = text(both, paths, rvd: false, managesService: false)
        #expect(isolated.contains("● Claude        write"))
        #expect(isolated.contains("rvd is not at ~/.local/bin/rvd\n"))
    }

    /// The dry run and setup plan from one place, which reads only.
    @Test func theWorkPlanWritesNothing() throws {
        try withTempHome { home, layout, launchctl in
            try FileManager.default.createDirectory(atPath: layout.piDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: layout.configDirectory, withIntermediateDirectories: true)
            let config = #"{"guard":{"mode":"observe","hosts":{"pi":"off"}}}"#
            try config.write(toFile: layout.configDirectory + "/config.json", atomically: true, encoding: .utf8)
            let before = try FileManager.default.subpathsOfDirectory(atPath: home.path).sorted()
            var environment = env(home: home, launchctl: launchctl)
            environment.managedEnforce = { _ in false }
            let planned = try SetupRun.workPlan(
                env: &environment, layout: layout, files: FileOps(fileManager: .default), force: false)
            #expect(planned.plan.steps.contains(.skipOff(.pi)))
            #expect(try FileManager.default.subpathsOfDirectory(atPath: home.path).sorted() == before)
            #expect(try String(contentsOfFile: layout.configDirectory + "/config.json", encoding: .utf8) == config)
        }
    }

    @Test func listsEachHostsActionAndTheServiceWithoutWriting() throws {
        let home = try isolatedHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let paths = OwnedPaths(home: home)
        let claude = paths.hostAdapter(for: .claude)
        let cursor = paths.hostAdapter(for: .cursor)
        let text = text(snapshot(paths, claude: .absentFile(claude), cursor: .occupied(cursor)), paths)
        #expect(text.hasPrefix("◆ rv setup · dry run · nothing was written\n"))
        #expect(text.contains("  ● Claude        write    ~/"))
        #expect(text.contains("holds another hook; --force"))
        #expect(text.contains("  ○ Grok          skip     not installed"))
        #expect(text.hasSuffix("> Apply it: rv setup\n"))
        #expect(text.contains("and start rvd"))
        #expect(text.contains("guard.mode") == false)
        #expect(text.contains(home.rawValue) == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.rawValue).isEmpty)

        let forced = self.text(
            snapshot(paths, claude: .wired(path: claude, existingData: Data()), cursor: .occupied(cursor)),
            paths, force: true, observe: true)
        #expect(forced.contains("refresh"))
        #expect(forced.contains("(already wired)"))
        #expect(forced.contains("replace"))
        #expect(forced.contains("Watch mode is gone. rv now stops only what can't be taken back."))
        #expect(forced.contains("guard.mode observe") == false)
    }

    @Test func dryRunRefusesJSON() {
        #expect(throws: (any Error).self) { try Setup.parse(["--dry-run", "--json"]) }
        #expect((try? Setup.parse(["--dry-run", "--force", "--observe"])) != nil)
    }
}
