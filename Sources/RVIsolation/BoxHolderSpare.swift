import RVIsolationCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The box VM's keeper outlives the run that started it. The first agent's
/// `rv-microvm run` spawns `rv-microvm hold` in a session of its own, so the
/// holder is that run's child, and the watch that kills every process a run
/// leaves behind recorded it. When the first agent ended, that kill took the
/// VM down under every agent that had joined the box (19 Dec 2026, build 10:
/// a second Pi died with exit 137 within a second of the first agent's end).
/// The holder ends the VM itself when its last agent does.
enum BoxHolderSpare {
    /// The processes among `recorded` that are a box holder: they run
    /// `helper` (rv's own `rv-microvm`) and lead their own session, and they
    /// are not `root`, the run itself. Read twice around the binary check,
    /// so a pid reused in between is not spared.
    static func holders(
        among recorded: Set<pid_t>, root: pid_t, helper: String, in table: some ProcessTable
    ) -> Set<pid_t> {
        var spared: Set<pid_t> = []
        for pid in recorded where pid != root && pid > 1 {
            guard case .found(let before) = table.lookup(pid), table.session(of: pid) == pid,
                let running = table.executable(pid), BoxHolderGroup.runs(running, helper),
                case .found(let after) = table.lookup(pid), after.isSameProcess(as: before),
                table.session(of: pid) == pid
            else { continue }
            spared.insert(pid)
        }
        return spared
    }
}
