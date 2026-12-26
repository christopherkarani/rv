import Foundation
import RVPolicy
import RVIsolationCore
import RVSecrets

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The holder (`rv-microvm hold`) of the project's box, as the secret
/// gateway sees it. The launch that opens a box spawns the holder in a
/// session of its own, so the holder stays in that launch's runtime as a
/// descendant. A later launch joins the open box: its agent's requests
/// leave the VM through that same holder, which is in no group of the
/// later launch, so the gateway refused them as spent from outside. The
/// holder becomes a second home of the joining launch's lease, and only
/// when it runs the `rv-microvm` this rv would start.
enum BoxHolderGroup {
    /// The process group of the holder `request` joins; nil when the launch
    /// is not a box seat, no box is held, or the holder runs another binary.
    static func joined(_ request: IsolatedLaunchRequest) -> ProcessGroupFact? {
        guard let profile = request.microVMProfile,
            let seat = microVMBoxSeat(profile: profile, command: request.command),
            let home = HomeDirectory.processEnvironment()["HOME"], home.hasPrefix("/"),
            let helper = MicroVMHelper.locate(workspace: profile.workspacePath)
        else { return nil }
        let layout = BoxProjectVMLayout(stateRoot: MicroVMHelper.stateRoot(home: home), project: seat.id)
        guard let data = BoxFileRead.contents(layout.seatRoster, limit: 1 << 20),
            let roster = try? JSONDecoder().decode(BoxSeatRoster.self, from: data).checked()
        else { return nil }
        return group(holder: roster.holderPID, helper: helper, in: HostProcessTable.make())
    }

    /// The holder's group while it leads one and runs `helper`. Captured on
    /// both sides of the binary read, so a pid reused between the reads is
    /// not taken for the holder.
    static func group(holder: pid_t, helper: String, in table: some ProcessTable) -> ProcessGroupFact? {
        guard let before = ProcessGroupRecovery.capture(pid: holder, in: table),
            let running = table.executable(holder), runs(running, helper),
            ProcessGroupRecovery.capture(pid: holder, in: table) == before
        else { return nil }
        return before
    }

    /// Whether `running` is the file at `helper`, compared as real paths.
    static func runs(_ running: ProcessExecutable, _ helper: String) -> Bool {
        let path: String
        switch running {
        case .path(let value): path = value
        case .file(let value, _): path = value
        }
        guard let real = realPath(helper) else { return false }
        return (realPath(path) ?? path) == real
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

extension SecretLaunchBroker {
    /// The runtime's own group, then the holder of the box `request` joins,
    /// if it is one (``BoxHolderGroup/joined(_:)``).
    func bind(_ lease: SecretLease, processGroup: ProcessGroupFact, joining request: IsolatedLaunchRequest) {
        bind(lease, processGroup: processGroup)
        if let holder = BoxHolderGroup.joined(request) { bind(lease, boxHolder: holder) }
    }
}
