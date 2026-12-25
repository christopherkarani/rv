import Foundation
import RVDomain
import RVPresentation

/// New agents get guarded on their own (install mockup, choice 5): a
/// LaunchAgent (`dev.rv.agent-watch`, macOS) or a systemd user path unit
/// (Linux) watches the folders and settings files agents live in and runs
/// `rv setup --background` when one changes. That run writes no output,
/// never uses `--force`, never touches a hook another tool owns or an agent
/// the person turned off, and only acts when rvd answers. It leaves what it
/// changed in a note that bare `rv` shows once. Any error: it changes
/// nothing and leaves the reason in the note for `rv doctor`.
enum AgentWatch {
    static let label = "dev.rv.agent-watch"
    /// launchd starts it at most this often.
    static let throttleSeconds = 15
    static let noteName = "agent-watch.json"

    static func plistPath(layout: OwnedPaths) -> String {
        layout.home.rawValue + "/Library/LaunchAgents/\(label).plist"
    }

    static func pathUnitPath(layout: OwnedPaths) -> String {
        layout.home.rawValue + "/.config/systemd/user/\(label).path"
    }

    static func serviceUnitPath(layout: OwnedPaths) -> String {
        layout.home.rawValue + "/.config/systemd/user/\(label).service"
    }

    static func notePath(layout: OwnedPaths) -> String {
        layout.configDirectory + "/" + noteName
    }

    /// Doctor's keeper (`rv doctor --heal`) is set up here: it puts back
    /// lost hooks, so the watch leaves those to it.
    static func keeperInstalled(layout: OwnedPaths, files: FileOps) -> Bool {
        ([SetupRun.keeperLaunchAgent(layout)] + SetupRun.keeperSystemdUnits(layout)).contains {
            files.fileManager.fileExists(atPath: $0)
        }
    }

    /// Every file rv writes for the watch, for uninstall.
    static func ownedFiles(layout: OwnedPaths) -> [String] {
        [plistPath(layout: layout), pathUnitPath(layout: layout), serviceUnitPath(layout: layout), notePath(layout: layout)]
    }

    /// Each agent's folder and settings file, and the folders new agents
    /// appear in. macOS also watches HOME itself (a new `~/.claude`);
    /// systemd watches a missing path until it appears, so Linux does not.
    static func watchedPaths(layout: OwnedPaths, includeHome: Bool) -> [String] {
        let home = layout.home.rawValue
        var paths: [String] = includeHome ? [home] : []
        paths += [home + "/.config", home + "/.gemini"]
        for owned in layout.hostAdapters {
            paths.append(owned.detectionDirectory)
            paths.append((owned.destination as NSString).deletingLastPathComponent)
        }
        paths += [
            layout.claudeSettings, layout.codexHooksJSON, layout.cursorHooksJSON, layout.antigravityHooksJSON,
            layout.openCodeConfig, layout.museSettings,
        ]
        var seen: Set<String> = []
        return paths.filter { seen.insert($0).inserted }
    }

    static func plist(rvPath: String, paths: [String]) -> String {
        let escape = LaunchAgentTemplate.xmlEscaped
        let watched = paths.map { "\t\t<string>\(escape($0))</string>" }.joined(separator: "\n")
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
            \t<key>Label</key>
            \t<string>\(label)</string>
            \t<key>ProgramArguments</key>
            \t<array>
            \t\t<string>\(escape(rvPath))</string>
            \t\t<string>setup</string>
            \t\t<string>--background</string>
            \t</array>
            \t<key>WatchPaths</key>
            \t<array>
            \(watched)
            \t</array>
            \t<key>ThrottleInterval</key>
            \t<integer>\(throttleSeconds)</integer>
            \t<key>RunAtLoad</key>
            \t<false/>
            \t<key>ProcessType</key>
            \t<string>Background</string>
            \t<key>StandardOutPath</key>
            \t<string>/dev/null</string>
            \t<key>StandardErrorPath</key>
            \t<string>/dev/null</string>
            </dict>
            </plist>

            """
    }

    /// systemd quotes: a path with a space or a backslash is written in
    /// C-style escapes so one entry stays one path.
    static func unitWord(_ path: String) -> String {
        guard path.contains(where: { $0 == " " || $0 == "\\" || $0 == "\"" }) else { return path }
        return "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func units(rvPath: String, paths: [String]) -> (path: String, service: String) {
        let changed = paths.map { "PathChanged=\($0)" }.joined(separator: "\n")
        let path = """
            [Unit]
            Description=rv: guard new agents on their own

            [Path]
            \(changed)
            TriggerLimitIntervalSec=\(throttleSeconds)s
            TriggerLimitBurst=1

            [Install]
            WantedBy=default.target

            """
        let service = """
            [Unit]
            Description=rv: guard new agents on their own

            [Service]
            Type=oneshot
            ExecStart=\(unitWord(rvPath)) setup --background
            StandardOutput=null
            StandardError=null

            """
        return (path, service)
    }

    /// Writes and loads the watch. Never fatal: a watch that cannot be set
    /// up only means a new agent waits for `rv setup`; the reason goes in
    /// the note.
    static func install(env: SetupEnvironment, layout: OwnedPaths, files: FileOps) {
        guard env.watchesAgents else { return }
        // A setup got this far: what an earlier background run hit is over.
        Note.clearProblem(layout: layout, files: files)
        do {
            switch env.supervisor {
            case .launchd:
                guard env.touchLaunchd else { return }
                let paths = watchedPaths(layout: layout, includeHome: true)
                try files.write(plist(rvPath: env.rvPath, paths: paths), to: plistPath(layout: layout))
                _ = try SetupRun.loadLaunchAgent(
                    env: env, plist: URL(fileURLWithPath: plistPath(layout: layout)), label: label)
            case .systemdUser:
                guard env.touchSystemd, env.systemctl.userManagerReachable() else { return }
                let rendered = units(rvPath: env.rvPath, paths: watchedPaths(layout: layout, includeHome: false))
                try files.write(rendered.service, to: serviceUnitPath(layout: layout))
                try files.write(rendered.path, to: pathUnitPath(layout: layout))
                try env.systemctl.enableNow(unit: label + ".path")
            }
        } catch {
            Note.record(problem: "the agent watch could not be set up; new agents wait for rv setup", layout: layout, files: files)
        }
    }

    /// Stops and removes the watch (uninstall). Best effort; the files are
    /// on uninstall's removal list either way.
    static func stop(env: SetupEnvironment) {
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        if env.supervisor == .launchd, env.touchLaunchd, files.fileExists(plistPath(layout: layout)) {
            for domain in LaunchdDomain.bootoutOrder(uid: env.uid()) {
                try? env.launchctl.bootout(domain: domain, label: label)
            }
        }
        if env.supervisor == .systemdUser, env.touchSystemd, files.fileExists(pathUnitPath(layout: layout)) {
            try? env.systemctl.disableNow(unit: label + ".path")
        }
    }

    /// What the last background runs changed, for bare `rv` to show once,
    /// and why the last one could not act, for `rv doctor`.
    struct Note: Equatable, Sendable, Codable {
        var changes: [String] = []
        var problem: String?

        static func read(layout: OwnedPaths, files: FileOps) -> Note? {
            let path = notePath(layout: layout)
            guard files.isSymbolicLink(path) == false, let data = files.readData(path) else { return nil }
            return try? JSONDecoder().decode(Note.self, from: data)
        }

        static func write(_ note: Note, layout: OwnedPaths, files: FileOps) {
            let path = notePath(layout: layout)
            guard files.isSymbolicLink(path) == false else { return }
            if note.changes.isEmpty, note.problem == nil {
                files.removeFile(atPath: path)
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(note), (try? files.createDirectory(atPath: layout.configDirectory)) != nil
            else { return }
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }

        static func record(changes: [String] = [], problem: String? = nil, layout: OwnedPaths, files: FileOps) {
            var note = read(layout: layout, files: files) ?? Note()
            note.changes += changes
            note.problem = problem
            write(note, layout: layout, files: files)
        }

        /// Why the last run could not act no longer holds.
        static func clearProblem(layout: OwnedPaths, files: FileOps) {
            guard var note = read(layout: layout, files: files), note.problem != nil else { return }
            note.problem = nil
            write(note, layout: layout, files: files)
        }

        /// The changes, once: they are cleared as they are read.
        static func take(layout: OwnedPaths, files: FileOps) -> [String] {
            guard var note = read(layout: layout, files: files), note.changes.isEmpty == false else { return [] }
            let changes = note.changes
            note.changes = []
            write(note, layout: layout, files: files)
            return changes
        }
    }
}

extension SetupRun {
    /// `rv setup --background`, run by the agent watch: guards agents that
    /// appeared and puts back rv's hooks that were lost, and nothing else.
    /// No output. It never starts or restarts rvd (an answer from rvd as it
    /// runs now is required), never replaces another tool's hook, never
    /// guards an agent turned off. On any error it changes nothing it has
    /// not already proven and leaves the reason in the note.
    static func background(_ env: SetupEnvironment) -> SetupOutcome {
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        guard env.managesService else { return SetupOutcome(stdout: "", exitCode: 0) }
        let before: HostAdapterInstallationSnapshot
        do {
            before = try inspectInstallations(layout: layout, env: env)
        } catch {
            AgentWatch.Note.record(problem: "the agent watch could not read your agents' settings", layout: layout, files: files)
            return SetupOutcome(stdout: "", exitCode: 1)
        }
        // Cheap first: nothing to guard means no rvd round trip at all.
        let waiting = HookHost.setupSlotOrder.filter { [.absentFile, .broken].contains(before.state(for: $0)) }
        let recorded = GuardedAgents.read(layout: layout, files: files)?.hosts
        // With doctor's keeper installed, a lost hook (an agent rv already
        // guarded) is the keeper's to put back: two background runs writing
        // the same settings file must never race. The watch then only acts
        // for an agent rv has not guarded yet.
        let keeperOwnsLostHooks = AgentWatch.keeperInstalled(layout: layout, files: files)
        let mine = keeperOwnsLostHooks ? waiting.filter { recorded?.contains($0) != true } : waiting
        guard mine.isEmpty == false else {
            AgentWatch.Note.clearProblem(layout: layout, files: files)
            return SetupOutcome(stdout: "", exitCode: 0)
        }
        guard env.serviceAnswersNow() else {
            AgentWatch.Note.record(problem: "rvd wasn't answering, so a new agent waits for rv setup", layout: layout, files: files)
            return SetupOutcome(stdout: "", exitCode: 1)
        }
        let hookFiles = SetupFindings.hookFiles(layout: layout, files: files)
        var quiet = QuietSetupPhases()
        do {
            let performed = try perform(env, force: false, guardRequest: .keep, startsService: false, phases: &quiet)
            let findings = SetupFindings.make(
                before: performed.before, report: performed.report, recorded: recorded, story: .check, layout: layout,
                hookFiles: hookFiles, now: Date())
            GuardedAgents.write(findings.wired, layout: layout, files: files)
            let lines = findings.changes.compactMap { $0.note(off: findings.notAsking[$0.host]) }
            AgentWatch.Note.record(changes: lines, layout: layout, files: files)
            return SetupOutcome(stdout: "", exitCode: 0)
        } catch {
            AgentWatch.Note.record(problem: "the agent watch stopped: \(setupFailurePhrase(error, command: .setup))", layout: layout, files: files)
            return SetupOutcome(stdout: "", exitCode: 1)
        }
    }
}
