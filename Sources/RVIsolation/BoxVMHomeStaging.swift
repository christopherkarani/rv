#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVSecrets

/// The micro-VM half of box home staging (plan piece 3.5 in the VM): the
/// same `BoxAgentLaunchPlan` the cage writes into its private home, staged
/// on the host into one launch's folder under the project's
/// `BoxProjectVMLayout.homeStage`. The warm VM shares that folder
/// read-only and `rv-box-init --home` copies it into the guest home disk
/// before the agent starts (rules in ``BoxHomeStage``).
///
/// The guest copies as its own user, whose uid is not the Mac user's, so
/// the staged files are world-readable (0644, folders 0755). On the Mac
/// they sit under the project's 0700 VM folder, and they hold what any box
/// file holds: placeholders, gateway URLs and settings, never a login.
extension BoxAgentLaunchStaging {
    /// Plans the box home for a VM launch of `agent` and writes it into
    /// `<stageRoot>/<token>`. Nil, with nothing left behind, when there is
    /// no host home or the folder could not be written.
    @discardableResult
    package static func stageGuestHome(
        agent: BoxAgentLogin, lease: [(name: String, value: String)], stageRoot: String, token: String,
        workspace: String, projectPathInBox: String?, hostHome: String? = nil, now: Date = Date(),
        mcpBridge: BoxMCPBridge.Endpoint? = nil
    ) -> BoxAgentLaunchPlan? {
        guard BoxHomeStage.isToken(token),
            let plan = launchPlan(
                agent: agent, lease: lease, workspace: workspace, projectPathInBox: projectPathInBox,
                hostHome: hostHome, now: now, githubAPISocket: BoxGitHubRelay.guestSocket, mcpBridge: mcpBridge,
                wall: "linux")
        else { return nil }
        guard BoxHomeStaging.writeStage(plan.home, stageRoot: stageRoot, folder: "\(stageRoot)/\(token)") else {
            return nil
        }
        return plan
    }
}

extension BoxAgentLaunchStaging {
    /// The box seat's launch of `agent`, after ``recordCopy``: starts the
    /// project's Mac-only MCP bridge when one is needed, and stages the
    /// guest home. The stage token (nil when nothing was staged) and the
    /// bridge, whose port the VM must relay.
    static func stageBoxSeat(
        agent: BoxAgentLogin, lease: [(name: String, value: String)], layout: BoxProjectVMLayout,
        workspace: String, hostHome: String, egressPort: Int? = nil, gatewayPort: Int? = nil
    ) -> (homeStage: String?, mcpBridge: BoxMCPBridge.Endpoint?) {
        // Every agent's Mac-only servers: their stand-ins go into the
        // staged home (Claude's in a file its command line names).
        let bridge = BoxMCPBridge.ensure(
            project: workspace, hostHome: hostHome, agent: agent, preferredPort: BoxWarmPorts.read(layout: layout)?.mcp)
        let token = BoxHomeStage.newToken()
        let staged = stageGuestHome(
            agent: agent, lease: lease, stageRoot: layout.homeStage, token: token, workspace: workspace,
            projectPathInBox: workspace, mcpBridge: bridge)
        // The next run asks for these ports first, so the warm VM's relays
        // still reach rv and the holder can hand it over (``BoxWarmPorts``).
        BoxWarmPorts.write(BoxWarmPorts(egress: egressPort, gateway: gatewayPort, mcp: bridge?.port), layout: layout)
        return (staged == nil ? nil : token, bridge)
    }
}

extension BoxVMHomecoming {
    /// Before every launch in the project's VM, an agent's or a plain
    /// command's: what the VM's copy of the project is compared with when
    /// it comes home. The VM copies this box volume on its first boot, so
    /// that is the baseline. Every later boot refreshes the guest tree
    /// from it, so a launch that boots makes the box volume as found here
    /// the baseline again (the holder promotes this record when it boots).
    /// Without it a file deleted in the box would stay in the project.
    static func recordCopy(layout: BoxProjectVMLayout, boxRoot: String) {
        if isSeeded(layout: layout) == false {
            recordFirstCopy(layout: layout, boxRoot: boxRoot)
        } else {
            recordNextBaseline(layout: layout, boxRoot: boxRoot)
        }
    }
}

extension BoxHomeStage {
    /// A fresh launch token: 32 lowercase hex digits.
    package static func newToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

extension BoxHomeStaging {
    /// Writes `plan` into a new launch folder: rv-owned files under
    /// `owned/`, copied user files under `copied/`. `stageRoot` is made
    /// when missing (its parent 0700); `folder` must not exist yet. No link
    /// is followed or written through. False when anything failed; a
    /// folder this call made is then removed again.
    static func writeStage(_ plan: BoxHomeStagingPlan, stageRoot: String, folder: String) -> Bool {
        let parent = (stageRoot as NSString).deletingLastPathComponent
        guard (try? FileManager.default.createDirectory(
            atPath: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
            isRealDirectory(parent),
            makeShared(stageRoot, mayExist: true),
            makeShared(folder, mayExist: false)
        else { return false }
        guard writeFiles(plan, folder: folder) else {
            try? FileManager.default.removeItem(atPath: folder)
            return false
        }
        return true
    }

    private static func writeFiles(_ plan: BoxHomeStagingPlan, folder: String) -> Bool {
        for file in plan.files {
            guard safeRelative(file.path), BoxHomeStage.isStageablePath(file.path) else { continue }
            let kind = file.rvOwned ? BoxHomeStage.ownedFolder : BoxHomeStage.copiedFolder
            var current = "\(folder)/\(kind)"
            guard makeShared(current, mayExist: true) else { return false }
            for component in file.path.split(separator: "/").dropLast() {
                current += "/\(component)"
                guard makeShared(current, mayExist: true) else { return false }
            }
            guard writeShared("\(folder)/\(kind)/\(file.path)", contents: file.contents) else { return false }
        }
        return true
    }

    /// A 0755 folder that is a real directory, not a link.
    private static func makeShared(_ path: String, mayExist: Bool) -> Bool {
        if mkdir(path, 0o755) != 0 {
            guard errno == EEXIST, mayExist else { return false }
        }
        guard isRealDirectory(path) else { return false }
        return chmod(path, 0o755) == 0
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// A new 0644 regular file; an existing name fails.
    private static func writeShared(_ path: String, contents: Data) -> Bool {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return false }
        let bytes = Array(contents)
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return stagedWrite(fd, base + offset, buffer.count - offset)
            }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            offset += count
        }
        // The umask may have narrowed the mode; the guest user must read it.
        let modeSet = fchmod(fd, 0o644) == 0
        let closed = close(fd) == 0
        return offset == bytes.count && modeSet && closed
    }
}

/// `write(2)`, named apart from `BoxHomeStaging.write`.
private func stagedWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}
