/// One micro-VM per project while its agents run (plan pieces 1.3, 1.6, 1.7, 1.9):
/// where its disks live, what the guest mounts, when it stops, where a
/// second agent works, and which Mac ports the box may reach.
///
/// This file is compiled into two modules. `Packages/rv-microvm` cannot
/// import RVIsolation, so `RVMicroVMCore/BoxProjectVM.swift` there is a
/// symlink to this file (same arrangement as `ProtectedWorkspacePaths`).
/// The Linux Firecracker backend reads the same plans. Keep it pure: no
/// imports, no I/O, no clock reads (time comes in as seconds).

// MARK: - Project identity and disk layout (1.3, 1.6, 1.7)

/// The stable name of one project's VM. The host derives it from the
/// project's canonical path (`BoxProjectIdentity` in RVIsolation hashes
/// it); this type only checks its form, so it is safe as a directory name.
package struct BoxProjectID: Hashable, Sendable {
    package let rawValue: String

    /// 16...64 lowercase hex digits.
    package init?(_ rawValue: String) {
        guard (16...64).contains(rawValue.utf8.count),
            rawValue.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) })
        else { return nil }
        self.rawValue = rawValue
    }
}

/// Where one project's VM keeps its state, under the micro-VM state root
/// (`~/.config/rv/microvm`). Each disk is its own file so a project can be
/// forgotten (`rm -r projects/<id>`) without touching another.
package struct BoxProjectVMLayout: Equatable, Sendable {
    package let stateRoot: String
    package let project: BoxProjectID

    package init(stateRoot: String, project: BoxProjectID) {
        var root = stateRoot
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        self.stateRoot = root
        self.project = project
    }

    package var directory: String { "\(stateRoot)/projects/\(project.rawValue)" }
    /// The private copy of the project (1.3). Lives only in the VM: the
    /// real folder is never mounted over and never written by the guest.
    package var projectDisk: String { "\(directory)/project.ext4" }
    /// The guest user's home and caches (1.3). Survives runs and reboots.
    package var homeDisk: String { "\(directory)/home.ext4" }
    /// Build folders (1.7): `node_modules`, `.venv`, `target`, `.build`.
    /// Linux builds land here, never in the Mac folder.
    package var buildDisk: String { "\(directory)/build.ext4" }
    /// Claude's own login where the VM has no shared folders
    /// (``BoxGuestDevices/signIn``): one per project, and only the box
    /// writes or reads it.
    package var loginDisk: String { "\(directory)/login.ext4" }
    /// Per-launch box home files rv stages for the guest (owner-only, one
    /// folder per launch), shared read-only at ``BoxHomeStage/guestDirectory``.
    /// Placeholders and settings only, never a real login.
    package var homeStage: String { "\(directory)/home-stage" }
    /// The warm VM's record (``BoxVMWarmth`` and its timestamps).
    package var stateFile: String { "\(directory)/vm.json" }
    /// One project, one VM: holders of this lock own the running VM.
    package var lockFile: String { "\(directory)/vm.lock" }
}

/// How big each disk starts. Sparse files: unused space costs nothing on
/// APFS, so the sizes are ceilings, not allocations.
package enum BoxDiskSizing {
    package static let gibibyte: UInt64 = 1 << 30
    package static let homeDiskBytes: UInt64 = 16 * gibibyte
    package static let buildDiskBytes: UInt64 = 32 * gibibyte
    package static let minimumProjectDiskBytes: UInt64 = 8 * gibibyte
    /// One small file, and ext4's own needs.
    package static let loginDiskBytes: UInt64 = 64 << 20

    /// Room for the copy, its git history growing, and the agent's edits:
    /// three times the tree, never under ``minimumProjectDiskBytes``,
    /// rounded up to a whole GiB.
    package static func projectDiskBytes(treeBytes: UInt64) -> UInt64 {
        let (tripled, overflow) = treeBytes.multipliedReportingOverflow(by: 3)
        let wanted = overflow ? UInt64.max - gibibyte : max(tripled, minimumProjectDiskBytes)
        let whole = (wanted + gibibyte - 1) / gibibyte
        return whole * gibibyte
    }

    /// The disk the first start needs in total, for the preflight line.
    package static func firstStartBytes(treeBytes: UInt64) -> UInt64 {
        // Sparse: the real cost is the copy itself plus a little metadata.
        treeBytes + homeDiskBytes / 64 + buildDiskBytes / 64
    }
}

// MARK: - What the guest mounts (1.3, 1.4, 1.7)

/// One step of the guest's box setup, run in order by the guest init
/// (`Packages/rv-microvm/image/guest-init/rv-box-init`).
package enum BoxGuestStep: Equatable, Sendable {
    /// Mount an ext4 block device.
    case mountDisk(device: String, at: String)
    /// Copy `source` into `destination` once; `marker` records that the
    /// copy finished, so a reattach or reboot never copies again.
    case seedOnce(source: String, destination: String, marker: String)
    /// Bring what changed in `source` (your folder, as rv's masked box
    /// copy) since the last copy or refresh into `destination`, the box's
    /// own tree. `state` records what the Mac gave the box last time; a
    /// name the box changed since stays the box's (``BoxGuestPlan/syncState``).
    case refresh(source: String, destination: String, state: String)
    /// Bind `source` over `target` (creating both directories).
    case bind(source: String, target: String)
    /// Give the guest user ownership of a directory.
    case own(path: String)
    /// Unmount a share once its job is done (the read-only seed source):
    /// a warm VM outlives the workspace session whose masked copy it was.
    case unmount(path: String)
    /// Refuse to continue if the guest has any network interface but `lo`.
    case requireNoNetworkInterface

    /// The line the guest init reads. Fields are tab-separated; paths are
    /// absolute and the plan refuses tabs and newlines in them.
    package var line: String {
        switch self {
        case .mountDisk(let device, let at): "mount\t\(device)\t\(at)"
        case .seedOnce(let source, let destination, let marker): "seed\t\(source)\t\(destination)\t\(marker)"
        case .refresh(let source, let destination, let state): "refresh\t\(source)\t\(destination)\t\(state)"
        case .bind(let source, let target): "bind\t\(source)\t\(target)"
        case .own(let path): "own\t\(path)"
        case .unmount(let path): "unmount\t\(path)"
        case .requireNoNetworkInterface: "no-nic"
        }
    }
}

/// Where the box disks appear in the guest. Virtio block devices are named
/// in attach order, and each runtime attaches something first.
package struct BoxGuestDevices: Equatable, Sendable {
    package let project: String
    package let home: String
    package let build: String
    /// Claude's own login (``BoxClaudeLogin``) on a disk of its own; nil
    /// where the runtime shares a host folder for it instead.
    package let signIn: String?

    package init(project: String, home: String, build: String, signIn: String? = nil) {
        self.project = project
        self.home = home
        self.build = build
        self.signIn = signIn
    }

    /// Firecracker: the root filesystem is `vda`, the box disks follow.
    /// `vde` is the scratch disk, which `rv-guest-init` takes.
    package static let firecracker = BoxGuestDevices(
        project: "/dev/vdb", home: "/dev/vdc", build: "/dev/vdd", signIn: "/dev/vdf")
    /// Containerization on the Mac: the init filesystem is `vda` and the
    /// container root filesystem `vdb`; block mounts follow in order.
    package static let containerization = BoxGuestDevices(project: "/dev/vdc", home: "/dev/vdd", build: "/dev/vde")
}

/// Builds the guest setup for one project. The disks appear as virtio
/// block devices in attach order (``BoxGuestDevices``).
package enum BoxGuestPlan {
    /// The block devices, in the order the runner attaches them (Firecracker).
    package static let projectDevice = BoxGuestDevices.firecracker.project
    package static let homeDevice = BoxGuestDevices.firecracker.home
    package static let buildDevice = BoxGuestDevices.firecracker.build
    /// Where the project disk is mounted; the tree itself is a directory in
    /// it, so the seed marker and agent worktrees sit beside the tree.
    package static let projectDiskMount = "/rv/project"
    package static let projectTree = "/rv/project/tree"
    package static let seedMarker = "/rv/project/.seeded"
    /// What the Mac last gave the box, name by name (the Mac's content and
    /// the box's stamp right after), written by the seed and each refresh.
    /// Beside the tree, so the agent's own files never collide with it.
    package static let syncState = "/rv/project/.rv-synced"
    package static let worktrees = "/rv/project/worktrees"
    package static let buildMount = "/rv/build"
    /// rv's masked copy of the project folder, shared read-only at every
    /// boot (the first seed, then each refresh) and unmounted right after.
    package static let sourceShare = "/run/rv/source"
    /// Build folders kept on the box-only build volume (1.7).
    package static let buildFolders = ["node_modules", ".venv", "target", ".build"]
    /// Folder names never copied into a box, at any depth: the build
    /// folders, plus caches that tools rebuild and that only weigh. Kept
    /// to names no project uses for its own sources: `dist`, `build` and
    /// `out` are often checked in, so they are copied. The cage's box copy
    /// (`WorkspaceTreeCopy`), the review, the VM's seed and refresh
    /// (`rv-box-init`, `skipped_folders`) and homecoming all read this list.
    package static let copySkippedFolders = buildFolders + [
        ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".gradle", ".tox",
        "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", "DerivedData",
    ]

    /// Whether a folder entry named `name` stays out of every box copy.
    /// The VM side (guest init, export, homecoming) goes by the name
    /// alone; a copy made on the Mac asks
    /// ``skipsInCopy(_:isDirectory:hasSibling:)``.
    package static func skipsInCopy(_ name: String) -> Bool { copySkippedFolders.contains(name) }

    /// The build files `target` is build output beside (Rust, Maven, sbt).
    package static let targetBuildFiles = ["Cargo.toml", "pom.xml", "build.sbt"]

    /// Whether the entry `name`, in a folder where `hasSibling` answers
    /// for the other names, stays out of a box copy made on the Mac: only
    /// a folder (never a file or a link) with a skipped name, and `target`
    /// only beside Cargo.toml, pom.xml or build.sbt (elsewhere it may be
    /// source). `isDirectory` is asked only for a skipped name.
    package static func skipsInCopy(_ name: String, isDirectory: () -> Bool, hasSibling: (String) -> Bool) -> Bool {
        guard copySkippedFolders.contains(name) else { return false }
        if name == "target", targetBuildFiles.contains(where: hasSibling) == false { return false }
        return isDirectory()
    }

    // MARK: Other checkouts inside the project

    /// The name git gives a checkout's link to its repository.
    package static let gitMarkerName = ".git"
    /// The largest `.git` file read to tell a linked worktree.
    package static let maximumGitMarkerBytes = 4096

    /// Whether a `.git` file's bytes say its folder is a linked worktree
    /// (`git worktree add`): `gitdir: <repository>/worktrees/<name>`.
    /// Agents leave such checkouts inside a project (`.claude/worktrees`,
    /// `.worktrees`), each a whole other copy of the source. A box copy
    /// holds the folder but none of its contents, and every Mac-side walk
    /// (copy, publish, review, size) reads it as empty, so the real
    /// checkout is never written or removed. Submodules (`.../modules/<name>`)
    /// and a project that is itself a worktree (the walk's root) keep
    /// their contents.
    package static func isLinkedWorktreeMarker(_ bytes: some Collection<UInt8>) -> Bool {
        guard bytes.count <= maximumGitMarkerBytes else { return false }
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.hasPrefix("gitdir:") else { return false }
        let blank: Set<Character> = [" ", "\t", "\r", "\n", "\r\n"]
        var path = Substring(text.dropFirst("gitdir:".count))
        while let first = path.first, blank.contains(first) { path.removeFirst() }
        while let last = path.last, blank.contains(last) { path.removeLast() }
        guard path.isEmpty == false, path.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) == false else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return false }
        return parts[parts.count - 2] == "worktrees" && parts[parts.count - 1] != "." && parts[parts.count - 1] != ".."
    }

    /// rv's own refs in the project's `.git` (joining seats' branches
    /// `refs/heads/rv/<seat>`, and `refs/rv/...`) and their logs: the box
    /// keeps them; they never come home with the tree.
    package static let seatRefFolders = [".git/refs/heads/rv", ".git/refs/rv", ".git/logs/refs/heads/rv", ".git/logs/refs/rv"]

    /// Whether a tree-relative path is one of ``seatRefFolders`` or inside one.
    package static func isSeatRefPath(_ path: String) -> Bool {
        seatRefFolders.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// `.git/packed-refs` without rv's own refs (and the peeled line that
    /// follows one), as it comes home.
    package static func packedRefsWithoutSeatRefs(_ bytes: [UInt8]) -> [UInt8] {
        var kept: [ArraySlice<UInt8>] = []
        var droppedLast = false
        for line in bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            if line.first == UInt8(ascii: "^"), droppedLast { continue }
            droppedLast = false
            if let space = line.firstIndex(of: UInt8(ascii: " ")), line.first != UInt8(ascii: "#") {
                let ref = line[line.index(after: space)...]
                if ref.starts(with: Array("refs/heads/rv/".utf8)) || ref.starts(with: Array("refs/rv/".utf8)) {
                    droppedLast = true
                    continue
                }
            }
            kept.append(line)
        }
        return Array(kept.joined(separator: [UInt8(ascii: "\n")]))
    }

    package enum Refusal: Error, Equatable, Sendable {
        case projectPathNotAbsolute
        case projectPathUnusable
        case homeNotAbsolute
        /// The project path would land on top of rv's own guest paths.
        case projectPathReserved
    }

    /// The steps for `projectPath` (the same absolute path as on the Mac).
    /// `seeded` is the host's record that the first copy finished: before
    /// it the box copies the whole folder, after it every boot refreshes
    /// the box's tree from the folder (live folder: an edit on the Mac,
    /// such as a new `.env`, reaches the next start).
    package static func steps(
        projectPath: String, home: String, seeded: Bool, devices: BoxGuestDevices = .firecracker
    ) -> Result<[BoxGuestStep], Refusal> {
        guard projectPath.hasPrefix("/"), projectPath != "/" else { return .failure(.projectPathNotAbsolute) }
        guard isUsablePath(projectPath) else { return .failure(.projectPathUnusable) }
        guard home.hasPrefix("/"), isUsablePath(home) else { return .failure(.homeNotAbsolute) }
        for reserved in ["/rv", "/run", "/proc", "/sys", "/dev", "/.rv", "/etc", "/usr", "/bin", "/sbin", "/lib", home] {
            if projectPath == reserved || projectPath.hasPrefix(reserved + "/") || reserved.hasPrefix(projectPath + "/") {
                return .failure(.projectPathReserved)
            }
        }
        var steps: [BoxGuestStep] = [
            .requireNoNetworkInterface,
            .mountDisk(device: devices.project, at: projectDiskMount),
        ]
        // The share is the workspace volume rv masked (`.env` keys are
        // placeholders) before any runtime started. It goes as soon as the
        // copy or refresh is made: once the session closes, the real
        // folder is back at that path.
        if seeded {
            steps.append(.refresh(source: sourceShare, destination: projectTree, state: syncState))
        } else {
            steps.append(.seedOnce(source: sourceShare, destination: projectTree, marker: seedMarker))
        }
        steps.append(.unmount(path: sourceShare))
        steps += [
            .bind(source: projectTree, target: projectPath),
            .own(path: projectDiskMount),
            .mountDisk(device: devices.home, at: home),
            .own(path: home),
            .mountDisk(device: devices.build, at: buildMount),
            .own(path: buildMount),
        ]
        for folder in buildFolders {
            steps.append(.bind(source: "\(buildMount)/\(folder)", target: "\(projectPath)/\(folder)"))
            // The bind made the folder as root; the agent installs into it.
            steps.append(.own(path: "\(buildMount)/\(folder)"))
        }
        if let signIn = devices.signIn {
            steps.append(.mountDisk(device: signIn, at: BoxClaudeLogin.guestDirectory))
            steps.append(.own(path: BoxClaudeLogin.guestDirectory))
        }
        return .success(steps)
    }

    /// Whether the runner must share the folder (read-only) this boot:
    /// always, since every boot seeds or refreshes from it.
    package static func needsSourceShare(seeded: Bool) -> Bool { true }

    /// The plan file the guest init reads: one step per line.
    package static func render(_ steps: [BoxGuestStep]) -> String {
        steps.map(\.line).joined(separator: "\n") + "\n"
    }

    private static func isUsablePath(_ path: String) -> Bool {
        path.utf8.count <= 1024
            && !path.contains("\t") && !path.contains("\n") && !path.contains("\r") && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

/// What the guest init printed, read by the runner after it ran.
package enum BoxGuestInitOutput {
    /// Lines for the owner (the refresh's summary and the names the box
    /// kept): the ones starting `rv: `, without it (the runner says whose
    /// line it is), at most `limit`.
    package static func ownerLines(_ text: String, limit: Int = 4) -> [String] {
        Array(
            text.split(separator: "\n").filter { $0.hasPrefix("rv: ") }.map { printable(String($0.dropFirst(4))) }
                .prefix(limit))
    }

    /// Guest text made safe for the Mac terminal: every control character
    /// (C0, DEL, C1), line or paragraph separator and format character
    /// (bidi overrides, zero-width marks) becomes `?`, so a name or line
    /// from the VM cannot move the cursor, recolor or retitle the
    /// terminal. Newlines stay only `keepingNewlines`. The joiners and the
    /// soft hyphen stay, as in `DisplayedText`.
    package static func printable(_ text: String, keepingNewlines: Bool = false) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if keepingNewlines, scalar == "\n" {
                out.append(scalar)
            } else {
                out.append(isUnsafe(scalar) ? "?" : scalar)
            }
        }
        return String(out)
    }

    private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x200C, 0x200D: return false
        case 0..<0x20, 0x7F...0x9F: return true
        default: break
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// A failure that means the image's guest init predates the step
    /// rv asked for (an agent image older than this rv): the line to say.
    package static func outdatedImage(_ text: String) -> String? {
        guard text.contains("unknown step refresh") else { return nil }
        return "rv's agent image on this Mac is older than this rv (no live folder refresh); "
            + "run `rv-microvm prepare` for the current image"
    }
}

// MARK: - VM lifecycle (1.6)

/// One project's VM over time. A start joins the VM while it runs and
/// boots it when it is cold. The VM stops when its last agent ends: on
/// Apple's Virtualization framework a running or paused VM never hands
/// its memory back to the Mac, so nothing is kept warm (19 Dec 2026).
package enum BoxVMWarmth: Equatable, Sendable {
    /// Not running. The disks persist.
    case cold
    /// Booting; `attached` agents wait for it.
    case booting(attached: Int)
    /// Running with agents attached.
    case warm(attached: Int)
}

/// What the runner does next.
package enum BoxVMAction: Equatable, Sendable {
    case boot
    case reattach
    case stop
    case nothing
}

package enum BoxVMEvent: Equatable, Sendable {
    /// An agent asks to start in this project.
    case attach
    /// An agent session ended.
    case detach
    /// The VM finished booting.
    case ready
    /// The VM died or was stopped from outside.
    case lost
}

/// The pure transition function of the project's VM.
package enum BoxVMLifecycle {
    package static func next(
        _ state: BoxVMWarmth, _ event: BoxVMEvent, now: Double
    ) -> (state: BoxVMWarmth, action: BoxVMAction) {
        switch (state, event) {
        case (.cold, .attach):
            return (.booting(attached: 1), .boot)
        case (.booting(let n), .attach):
            return (.booting(attached: n + 1), .nothing)
        case (.booting(let n), .ready):
            return n > 0 ? (.warm(attached: n), .nothing) : (.cold, .stop)
        case (.booting(let n), .detach):
            return (.booting(attached: max(0, n - 1)), .nothing)
        case (.warm(let n), .attach):
            return (.warm(attached: n + 1), .reattach)
        case (.warm(let n), .detach):
            return n > 1 ? (.warm(attached: n - 1), .nothing) : (.cold, .stop)
        case (_, .lost):
            return (.cold, .nothing)
        default:
            return (state, .nothing)
        }
    }
}

// MARK: - More agents, one VM (1.6)

/// Where an agent works inside the shared VM. The first agent works in the
/// project tree; each agent that joins while others run gets its own git
/// worktree beside it, so two agents never edit the same checkout.
package enum BoxAgentSeat {
    /// `agent` is a launcher name (`claude`, `codex`, ...); `ordinal` counts
    /// the agents already attached (0 for the first).
    package static func workingDirectory(projectPath: String, agent: String, ordinal: Int) -> String? {
        guard ordinal > 0 else { return projectPath }
        guard isAgentName(agent) else { return nil }
        return "\(BoxGuestPlan.worktrees)/\(agent)-\(ordinal)"
    }
}

// MARK: - Ports (1.9)

/// Direction of a port crossing the wall.
package enum BoxPortDirection: Equatable, Sendable {
    /// The Mac's browser reaching the agent's dev server: same port on
    /// both sides, open with nothing to type.
    case macToBox
    /// The box reaching a service on the Mac: closed until the owner says
    /// yes, asked once per port per project.
    case boxToMac
}

package enum BoxPortDecision: Equatable, Sendable {
    case open
    case closed
    case ask
}

/// The owner's answers about box-to-Mac ports, for one project. A value:
/// the host persists it beside the project's VM state.
package struct BoxPortGrants: Equatable, Sendable {
    package private(set) var allowed: Set<Int> = []
    package private(set) var refused: Set<Int> = []

    package init(allowed: Set<Int> = [], refused: Set<Int> = []) {
        self.allowed = allowed.filter(Self.isPort)
        self.refused = refused.filter(Self.isPort).subtracting(self.allowed)
    }

    package static func isPort(_ port: Int) -> Bool { (1...65535).contains(port) }

    /// `reserved` are ports rv itself relays (its proxy and gateway): the
    /// box always reaches those, and nothing else may claim them.
    package func decide(_ port: Int, _ direction: BoxPortDirection, reserved: Set<Int>) -> BoxPortDecision {
        guard Self.isPort(port), !reserved.contains(port) else { return .closed }
        switch direction {
        case .macToBox:
            return .open
        case .boxToMac:
            if allowed.contains(port) { return .open }
            if refused.contains(port) { return .closed }
            return .ask
        }
    }

    /// Records the owner's one answer for this port in this project.
    package mutating func record(_ port: Int, yes: Bool) {
        guard Self.isPort(port) else { return }
        if yes {
            allowed.insert(port)
            refused.remove(port)
        } else {
            refused.insert(port)
            allowed.remove(port)
        }
    }
}

// MARK: - Relay-only network (1.4, 1.9)

/// The only ways out of a box: no network card, just host loopback ports
/// relayed to the same port on guest loopback. rv's proxy and gateway are
/// always relayed; a Mac port the owner said yes to joins them.
package enum BoxRelayPlan {
    /// Matches `RunOptions.maxRelayPorts` and RV_RELAY_MAX_PAIRS in the
    /// guest relay.
    package static let maxPorts = 8

    package enum Refusal: Error, Equatable, Sendable {
        /// rv's own proxy or gateway port is unusable.
        case invalidServicePort(Int)
        /// More approved Mac ports than the relay carries.
        case tooManyPorts(Int)
    }

    /// The relay ports for one boot: rv's services first, then the
    /// approved Mac ports in ascending order, without duplicates.
    package static func ports(services: [Int], grants: BoxPortGrants) -> Result<[Int], Refusal> {
        var out: [Int] = []
        for port in services {
            guard BoxPortGrants.isPort(port) else { return .failure(.invalidServicePort(port)) }
            if !out.contains(port) { out.append(port) }
        }
        for port in grants.allowed.sorted() where !out.contains(port) {
            out.append(port)
        }
        guard out.count <= maxPorts else { return .failure(.tooManyPorts(out.count)) }
        return .success(out)
    }
}
