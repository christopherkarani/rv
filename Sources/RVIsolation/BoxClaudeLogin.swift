/// Claude's own login in a box, as both ends of it need to know it: where it
/// is on the host and in the guest.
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
/// One folder of this host for every box, so a second project starts signed
/// in: virtiofs shares it on a Mac, rv's `FolderShare` on Linux, and neither
/// looks at what goes through. `CLAUDE_SECURESTORAGE_CONFIG_DIR` moves only
/// Claude's login file there; its settings, history and memory stay in each
/// box's own home. Should Claude stop reading that variable, it keeps the
/// login in the box's home disk instead: one sign-in per project, nothing
/// worse.
package enum BoxClaudeLogin {
    /// Read by Claude Code: the folder for its login file alone.
    package static let storageVariable = "CLAUDE_SECURESTORAGE_CONFIG_DIR"
    /// Under `/rv`, which ``BoxGuestPlan`` reserves.
    package static let guestDirectory = "/rv/claude-login"
    /// The file Claude writes there. rv only checks that it exists and
    /// deletes it on sign-out, never opening it.
    package static let fileName = ".credentials.json"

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
