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
    static func text(
        snapshot: HostAdapterInstallationSnapshot, paths: OwnedPaths, force: Bool, observe: Bool,
        ink: Ink = Ink(colorOffPalette), width: Int = 80
    ) -> String {
        let home = paths.home.rawValue
        func shown(_ path: String) -> String {
            path.hasPrefix(home + "/") ? "~" + String(path.dropFirst(home.count)) : path
        }
        var rows: [Screen.Row] = []
        for host in HookHost.setupSlotOrder {
            let installation = snapshot.installation(for: host)
            let destination = shown(paths.hostAdapter(for: host).destination)
            let action: (Mark, String, String)
            switch installation.setupPlan(force: force) {
            case .skipUndetected:
                action = (.off, "skip     ", "not installed on this machine")
            case .skipOccupied:
                action = (.watching, "skip     ", "\(destination) holds another hook; --force backs it up to *.bak and replaces it")
            case .forceClearThenWrite:
                action = (.watching, "replace  ", "\(destination) (backed up to *.bak first)")
            case .write(let existing) where existing == nil:
                action = (.live, "write    ", destination)
            case .write:
                action = installation.state == .wired
                    ? (.live, "refresh  ", "\(destination) (already wired)")
                    : (.watching, "repair   ", destination)
            }
            rows.append(Screen.Row(host.displayName, [Screen.Span(action.1), Screen.Span(action.2, .detail)], mark: action.0))
        }
        rows.append(Screen.Row(
            "Service", [Screen.Span("write    "), Screen.Span("\(shown(paths.evaluateServiceFile)) and start rvd", .detail)],
            mark: .live))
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
        screen.blocks += [.gap, .next("Apply it", command: apply)]
        return screen.render(ink, width: width)
    }
}
