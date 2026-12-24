import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVTheme

/// `rv setup --details`: one row per agent rv knows, whether or not it is
/// installed. Read-only: nothing is written or started.
///
///     ✓ Claude       guarded
///     ◐ Codex        isn't asking rv · in Codex, type /hooks and trust rv
///     ◐ Cursor       another tool owns its hook · rv setup --force
///       Grok         not installed
///       Pi           off: you turned rv off for it
enum SetupDetails {
    enum Row: Equatable, Sendable {
        case guarded
        /// rv's hook is in place and the agent's own settings keep it off.
        case notAsking(HookOff)
        case notGuardedYet
        case damaged
        case otherTool
        case notInstalled
        case off
    }

    static func row(_ state: DoctorHostState, off: Bool, use: HookUse? = nil) -> Row {
        if state == .missing { return .notInstalled }
        if off { return .off }
        if case .off(let why)? = use { return .notAsking(why) }
        switch state {
        case .wired: return .guarded
        case .occupied: return .otherTool
        case .broken: return .damaged
        case .absentFile, .missing: return .notGuardedYet
        }
    }

    static func text(rows: [(HookHost, Row)], ink: Ink) -> String {
        let width = (rows.map(\.0.displayName.count).max() ?? 0) + 2
        return rows.map { host, row in
            let name = host.displayName.padding(toLength: width, withPad: " ", startingAt: 0)
            switch row {
            case .guarded:
                return "\(ink.done) \(name)guarded"
            case .notAsking(let off):
                let fix = HookOffWords.fix(host, off)
                return "\(ink.watched) \(name)isn't asking rv · \(HookOffWords.fixIsCommand(host, off) ? ink.command(fix) : fix)"
            case .notGuardedYet:
                return "\(ink.watched) \(name)installed, not guarded yet · \(ink.command("rv setup"))"
            case .damaged:
                return "\(ink.watched) \(name)rv's hook is damaged · \(ink.command("rv setup"))"
            case .otherTool:
                return "\(ink.watched) \(name)another tool owns its hook · \(ink.command("rv setup --force"))"
            case .notInstalled:
                return "  " + ink.detail(name + "not installed")
            case .off:
                return "  " + ink.detail(name + "off: you turned rv off for it")
            }
        }.joined(separator: "\n") + "\n"
    }

    /// Every agent, installed ones first, each group by name.
    static func live(env: SetupEnvironment, palette: Palette) throws(SetupError) -> String {
        let layout = OwnedPaths(home: env.home)
        let snapshot = try SetupRun.inspectInstallations(layout: layout, env: env)
        var off: Set<HookHost> = []
        if env.managedEnforce(env.home) == false,
           case .entries(let entries) = HostModeStore(
               configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
           ).read()
        {
            off = Set(entries.filter { $0.value == .off }.keys)
        }
        let uses = SetupRun.hookUse(snapshot, env: env)
        let rows = SetupScreenWords.sorted(HookHost.setupSlotOrder).map { host in
            (host, row(snapshot.state(for: host), off: off.contains(host), use: uses[host]))
        }
        let installed = rows.filter { $0.1 != .notInstalled }
        let absent = rows.filter { $0.1 == .notInstalled }
        return text(rows: installed + absent, ink: Ink(palette))
    }
}
