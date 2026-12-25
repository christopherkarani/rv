/// Claude's own login in a box, as both ends of it need to know it: where it
/// is in the guest, the commands that look for it and remove it there, and
/// the request that asks a running box to.
///
/// Compiled into two modules like `BoxProjectVM.swift`: `RVMicroVMCore` in
/// `Packages/rv-microvm` has a symlink to this file. Keep it pure: no
/// imports, no I/O. What rv does about the login on the host is
/// `BoxClaudeSignIn`.

/// Where Claude Code keeps its subscription login in a box. Claude signs
/// itself in inside the box (`/login`, Anthropic's own flow) and writes
/// its login file to this folder; rv never reads, keeps or swaps it.
/// Anthropic's terms bar developers from collecting, storing or
/// intermediating Claude.ai credentials, and allow an end user signing in
/// to the unmodified Claude Code binary where a platform hosts it.
///
/// One folder for every box on the Mac, so a second project starts signed
/// in. `CLAUDE_SECURESTORAGE_CONFIG_DIR` moves only Claude's login file
/// there; its settings, history and memory stay in each box's own home.
/// Should Claude stop reading that variable, it keeps the login in the
/// box's home disk instead: one sign-in per project, nothing worse.
///
/// Firecracker has no shared folders, so on Linux it is a disk of the
/// project's (``BoxProjectVMLayout/loginDisk``): one sign-in per project,
/// on a disk rv never opens.
package enum BoxClaudeLogin {
    /// Read by Claude Code: the folder for its login file alone.
    package static let storageVariable = "CLAUDE_SECURESTORAGE_CONFIG_DIR"
    /// Under `/rv`, which ``BoxGuestPlan`` reserves.
    package static let guestDirectory = "/rv/claude-login"
    /// The file Claude writes there. rv only checks that it exists and
    /// deletes it on sign-out, never opening it.
    package static let fileName = ".credentials.json"
    private static let guestFile = "\(guestDirectory)/\(fileName)"

    /// Guest argv, for root: ends with ``presentStatus`` when a login is
    /// there and ``absentStatus`` when none is. Any other end says nothing.
    package static let checkArguments = [
        "/bin/sh", "-c", #"test -f "$1" || exit \#(absentStatus)"#, "rv-login", guestFile,
    ]
    package static let presentStatus: Int32 = 0
    package static let absentStatus: Int32 = 3

    /// Guest argv, for root: ends with 0 once no login is there.
    package static let removeArguments = ["/bin/rm", "-f", "--", guestFile]

    /// The owner-only host folder under the micro-VM state root.
    package static func hostFolder(stateRoot: String) -> String {
        var root = stateRoot
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return "\(root)/claude-login"
    }

    /// Set on every session of a box booted with the share.
    package static var environment: [String] { ["\(storageVariable)=\(guestDirectory)"] }

    /// `entries` with rv's value for ``storageVariable`` in place of any other.
    package static func applied(to entries: [String]) -> [String] {
        entries.filter { $0.hasPrefix(storageVariable + "=") == false } + environment
    }
}

extension BoxAttachRequest {
    /// Schema 3 asks a running box to remove Claude's login. A holder from
    /// before it refuses it rather than start it as an agent.
    package static let signOutSchema = 3

    /// The request `rv-microvm sign-out` sends. It names no project: the
    /// socket is the box's own. A holder takes this one and no variation.
    package static var signOut: BoxAttachRequest {
        var request = BoxAttachRequest(
            project: "", image: "", agent: "rv-sign-out", command: [], environment: [], terminal: false,
            relayPorts: [], publishPorts: [])
        request.schema = signOutSchema
        return request
    }
}
