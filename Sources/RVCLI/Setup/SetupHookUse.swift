import Foundation
import RVDomain
import RVPresentation

extension SetupRun {
    /// What the agents say about rv's hook once rv has turned its plugin on
    /// where an agent keeps a new one off.
    static func settleHookUse(
        wired hosts: [HookHost], occupied: [HookHost], env: SetupEnvironment
    ) -> [HookHost: HookUse] {
        var uses = hookUse(wired: hosts, occupied: occupied, env: env)
        let waiting = hosts.filter { uses[$0] == .off(.pluginOff) }
        if waiting.isEmpty == false {
            env.turnOnPlugins(waiting)
            uses.merge(env.hookUse(waiting)) { $1 }
        }
        return uses
    }

    /// What the agents with rv's hook, or with one rv can't read, say.
    /// Changes nothing.
    static func hookUse(_ snapshot: HostAdapterInstallationSnapshot, env: SetupEnvironment) -> [HookHost: HookUse] {
        hookUse(
            wired: HookHost.setupSlotOrder.filter { snapshot.state(for: $0) == .wired },
            occupied: HookHost.setupSlotOrder.filter { snapshot.state(for: $0) == .occupied }, env: env)
    }

    /// A hook slot rv can't read is another tool's hook, unless the agent
    /// refuses the file as well: only then does its answer count.
    private static func hookUse(
        wired: [HookHost], occupied: [HookHost], env: SetupEnvironment
    ) -> [HookHost: HookUse] {
        env.hookUse(wired + occupied).filter { host, use in
            guard occupied.contains(host) else { return true }
            guard case .off(.refused) = use else { return false }
            return true
        }
    }

    /// Names each agent that doesn't ask rv, for setup's plain output (the
    /// rv ink screen paints its own line).
    static func notAskingWarning(_ report: SetupReport) -> String {
        HookHost.setupSlotOrder.compactMap { host in
            report.notAsking[host].map { off in
                """
                rv setup: \(HookOffWords.what(host)). \(HookOffWords.why(host, off))
                fix: \(HookOffWords.fix(host, off))

                """
            }
        }.joined()
    }
}

extension SetupReport {
    /// The agents whose own settings keep rv's hook from running.
    var notAsking: [HookHost: HookOff] {
        uses.compactMapValues { use in
            guard case .off(let off) = use else { return nil }
            return off
        }
    }
}

extension SetupChange {
    /// What the agent watch notes about it for bare `rv`; nil when there is
    /// nothing to tell.
    func note(off: HookOff?) -> String? {
        let todo = off.map { ": " + HookOffWords.fix(host, $0) }
        switch self {
        case .newAgent(let host): return todo.map { "Found \(host.displayName)" + $0 } ?? "Now guarding \(host.displayName)"
        case .putBack(let host, _): return "Put back \(host.displayName)'s hook" + (todo ?? "")
        case .fixed(let host): return "Fixed \(host.displayName)'s hook" + (todo ?? "")
        case .updated(let host): return off.map { HookOffWords.closingLine(host, $0) }
        }
    }
}
