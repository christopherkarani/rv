import Foundation
import RVDomain

/// rv's keeper (`rv doctor --heal`) beside the other launch agents: run
/// when an agent's settings file changes, and every hour for the proof.
/// Never fatal: setup without the keeper still guards, and doctor still
/// finds and fixes everything the keeper would.
extension SetupRun {
    static let keeperLaunchAgentLabel = "dev.rv.keeper"
    static let keeperServiceUnit = "dev.rv.keeper.service"
    static let keeperPathUnit = "dev.rv.keeper.path"
    static let keeperTimerUnit = "dev.rv.keeper.timer"
    /// The hourly proof.
    static let keeperInterval = 3600
    /// launchd waits this long between two runs a burst of writes starts.
    static let keeperThrottle = 10

    static func keeperLaunchAgent(_ layout: OwnedPaths) -> String {
        layout.home.rawValue + "/Library/LaunchAgents/\(keeperLaunchAgentLabel).plist"
    }

    static func keeperSystemdUnits(_ layout: OwnedPaths) -> [String] {
        [keeperServiceUnit, keeperPathUnit, keeperTimerUnit].map { layout.home.rawValue + "/.config/systemd/user/" + $0 }
    }

    /// Every settings file the keeper watches: each agent's own file from
    /// setup's inspection paths, and the hook lists beside Codex's and
    /// Cursor's, for the agents in `hosts`.
    static func keeperWatchPaths(layout: OwnedPaths, hosts: Set<HookHost>) -> [String] {
        var paths: [String] = []
        for host in HookHost.setupSlotOrder where hosts.contains(host) {
            let destination = layout.hostAdapter(for: host).destination
            paths.append(destination)
            switch host {
            // Not only the hook's own file: these say whether the agent runs it.
            case .codex: paths += [layout.codexHooksJSON, layout.codexConfig]
            case .hermes: paths.append(layout.hermesConfig)
            case .openclaw: paths.append(layout.openClawConfig)
            case .cursor: paths.append(layout.cursorHooksJSON)
            case .muse: paths.append(MuseSettingsMerge.settingsPath(hooksPath: destination))
            default: break
            }
        }
        var seen: Set<String> = []
        return paths.filter { $0.contains("\n") == false && seen.insert($0).inserted }
    }

    /// `dev.rv.keeper`: `rv doctor --heal` on a settings change and hourly.
    static func keeperPlist(rvPath: String, home: String, watchPaths: [String]) -> String {
        let e = LaunchAgentTemplate.xmlEscaped
        let watch = watchPaths.map { "\t\t<string>\(e($0))</string>\n" }.joined()
        // launchd's PATH is short; agents are found the way the person's shell finds them.
        let path = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
            \t<key>Label</key>
            \t<string>\(keeperLaunchAgentLabel)</string>
            \t<key>ProgramArguments</key>
            \t<array>
            \t\t<string>\(e(rvPath))</string>
            \t\t<string>doctor</string>
            \t\t<string>--heal</string>
            \t</array>
            \t<key>WatchPaths</key>
            \t<array>
            \(watch)\t</array>
            \t<key>StartInterval</key>
            \t<integer>\(keeperInterval)</integer>
            \t<key>ThrottleInterval</key>
            \t<integer>\(keeperThrottle)</integer>
            \t<key>RunAtLoad</key>
            \t<false/>
            \t<key>ProcessType</key>
            \t<string>Background</string>
            \t<key>EnvironmentVariables</key>
            \t<dict>
            \t\t<key>PATH</key>
            \t\t<string>\(e(path))</string>
            \t</dict>
            \t<key>StandardOutPath</key>
            \t<string>/dev/null</string>
            \t<key>StandardErrorPath</key>
            \t<string>/dev/null</string>
            \t<key>LimitLoadToSessionType</key>
            \t<array>
            \t\t<string>Aqua</string>
            \t\t<string>Background</string>
            \t</array>
            </dict>
            </plist>

            """
    }

    /// The systemd user units: a oneshot service, a path unit on the
    /// settings files (none when there is nothing to watch), and an hourly
    /// timer. Nil when a path can't be written into a unit line.
    static func keeperUnits(rvPath: String, watchPaths: [String]) -> [(name: String, body: String)]? {
        guard let exec = try? SystemdUserTemplate.execStartQuoted(rvPath) else { return nil }
        let service = """
            [Unit]
            Description=rv keeper: puts rv's protection back
            StartLimitIntervalSec=0

            [Service]
            Type=oneshot
            ExecStart=\(exec) doctor --heal
            TimeoutStartSec=60

            """
        let timer = """
            [Unit]
            Description=rv keeper: proves rv every hour

            [Timer]
            OnActiveSec=10min
            OnUnitActiveSec=\(keeperInterval)s
            Unit=\(keeperServiceUnit)

            [Install]
            WantedBy=timers.target

            """
        var units: [(name: String, body: String)] = [(keeperServiceUnit, service), (keeperTimerUnit, timer)]
        if watchPaths.isEmpty == false {
            let lines = watchPaths.map { "PathChanged=" + $0.replacingOccurrences(of: "%", with: "%%") }
            let path = """
                [Unit]
                Description=rv keeper: watches agents' settings files

                [Path]
                \(lines.joined(separator: "\n"))
                Unit=\(keeperServiceUnit)

                [Install]
                WantedBy=default.target

                """
            units.append((keeperPathUnit, path))
        }
        return units
    }

    /// Writes the keeper for `hosts` and has the supervisor load it
    /// (`env.keeperService`). False when it isn't in place; setup goes on
    /// either way.
    @discardableResult
    static func writeKeeperAgent(
        env: SetupEnvironment, layout: OwnedPaths, files: FileOps, hosts: Set<HookHost>
    ) -> Bool {
        let watch = keeperWatchPaths(layout: layout, hosts: hosts)
        do {
            switch env.supervisor {
            case .launchd:
                try files.write(
                    keeperPlist(rvPath: env.rvPath, home: env.home.rawValue, watchPaths: watch), to: keeperLaunchAgent(layout))
            case .systemdUser:
                guard let units = keeperUnits(rvPath: env.rvPath, watchPaths: watch) else { return false }
                let directory = layout.home.rawValue + "/.config/systemd/user/"
                for unit in units { try files.write(unit.body, to: directory + unit.name) }
                if watch.isEmpty { files.removeFile(atPath: directory + keeperPathUnit) }
            }
        } catch {
            return false
        }
        env.keeperService(env, true)
        return true
    }

    /// `rv uninstall`: stop the keeper before its files go. Best effort.
    static func stopKeeperAgent(env: SetupEnvironment, layout: OwnedPaths, files: FileOps) {
        let present = env.supervisor == .launchd
            ? files.fileExists(keeperLaunchAgent(layout))
            : keeperSystemdUnits(layout).contains { files.fileExists($0) }
        if present { env.keeperService(env, false) }
    }

    /// The live `SetupEnvironment.keeperService`: loads (true) or stops
    /// (false) the keeper with launchd or the systemd user manager, only
    /// when this run owns the real one. Never fatal.
    static func liveKeeperService(_ env: SetupEnvironment, _ load: Bool) {
        let layout = OwnedPaths(home: env.home)
        switch env.supervisor {
        case .launchd:
            guard env.touchLaunchd else { return }
            if load {
                _ = try? loadLaunchAgent(
                    env: env, plist: URL(fileURLWithPath: keeperLaunchAgent(layout)), label: keeperLaunchAgentLabel)
            } else {
                let uid = env.uid()
                try? env.launchctl.bootout(domain: LaunchdDomain.user(uid), label: keeperLaunchAgentLabel)
                try? env.launchctl.bootout(domain: LaunchdDomain.gui(uid), label: keeperLaunchAgentLabel)
            }
        case .systemdUser:
            guard env.touchSystemd, env.systemctl.userManagerReachable() else { return }
            for (unit, path) in zip([keeperPathUnit, keeperTimerUnit], keeperSystemdUnits(layout).dropFirst())
            where load == false || env.fileManager.fileExists(atPath: path) {
                if load { try? env.systemctl.enableNow(unit: unit) } else { try? env.systemctl.disableNow(unit: unit) }
            }
        }
    }
}
