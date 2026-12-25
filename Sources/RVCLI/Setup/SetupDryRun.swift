import Foundation
import RVDomain
import RVPresentation
import RVTheme

/// `rv setup --dry-run`: what setup would write, from the same read-only
/// inspection setup itself plans from. Writes nothing and starts nothing.
/// The one look: the header says nothing was written, each agent is a
/// row (`○` setup leaves it alone, `◐` it would replace or repair, `●`
/// it would write or refresh), and the one next step applies it.
enum SetupDryRun {
    /// `managesService`: this run would own the real supervisor, so a
    /// missing rvd stops it before any agent.
    static func text(
        snapshot: HostAdapterInstallationSnapshot, plan: SetupWorkPlan, paths: OwnedPaths, rvdPath: String,
        managesService: Bool, force: Bool, observe: Bool, ink: Ink = Ink(colorOffPalette), width: Int = 80
    ) -> String {
        let home = paths.home.rawValue
        func shown(_ path: String) -> String {
            path.hasPrefix(home + "/") ? "~" + String(path.dropFirst(home.count)) : path
        }
        let stops = managesService && plan.steps.contains(.skipLaunchAgent)
        var rows: [Screen.Row] = []
        var service: (Mark, String, String) = (.live, "write    ", "\(shown(paths.evaluateServiceFile)) and start rvd")
        for step in plan.steps {
            let host: HookHost
            var action: (Mark, String, String)
            switch step {
            case .createConfigDirectory, .writeLaunchAgent:
                continue
            case .skipLaunchAgent:
                service = (.watching, "skip     ", "rvd is not at \(shown(rvdPath))" + (stops ? "; setup stops there" : ""))
                continue
            case .skipUndetected(let skipped):
                host = skipped
                action = (.off, "skip     ", "not installed on this machine")
            case .skipOff(let skipped):
                host = skipped
                action = (.off, "skip     ", "you turned rv off for it (rv host mode \(skipped.rawValue) block turns it on)")
            case .skipRuntimeMissing(let skipped, let interpreter):
                host = skipped
                action = (.watching, "skip     ", "its hook needs \(interpreter), which doesn't run here")
            case .skipOccupied(let skipped):
                host = skipped
                action = (.watching, "skip     ",
                          "\(shown(paths.hostAdapter(for: skipped).destination)) holds another hook; "
                              + "--force backs it up to *.bak and replaces it")
            case .forceClearThenWrite(let write):
                host = write.host
                action = (.watching, "replace  ",
                          "\(shown(paths.hostAdapter(for: host).destination)) (backed up to *.bak first)")
            case .write(let write):
                host = write.host
                let installation = snapshot.installation(for: host)
                let destination = shown(paths.hostAdapter(for: host).destination)
                if case .write(let existing) = installation.setupPlan(force: force), existing == nil {
                    action = (.live, "write    ", destination)
                } else {
                    action = installation.state == .wired
                        ? (.live, "refresh  ", "\(destination) (already wired)")
                        : (.watching, "repair   ", destination)
                }
            }
            if stops, action.0 != .off { action = (.off, "skip     ", "left as it is; rvd comes first") }
            rows.append(Screen.Row(host.displayName, [Screen.Span(action.1), Screen.Span(action.2, .detail)], mark: action.0))
        }
        rows.append(Screen.Row("Service", [Screen.Span(service.1), Screen.Span(service.2, .detail)], mark: service.0))
        var screen = Screen([
            .header(CommandVocabulary.Command.setup.rawValue, note: "dry run", right: "nothing was written"),
            .gap,
            .rows(rows),
        ])
        if observe {
            // Watch mode is gone: `--observe` installs in the one posture.
            screen.blocks += [.gap, .raw(SetupRun.watchModeGone)]
        }
        let apply = CommandVocabulary.Command.setup.invocation + (force ? " --force" : "")
        screen.blocks += [.gap, stops
            ? .next("See what is missing", command: CommandVocabulary.Command.doctor.invocation)
            : .next("Apply it", command: apply)]
        return screen.render(ink, width: width)
    }
}
