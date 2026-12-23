/// rv's box folders inside its config folder: the Linux micro-VM state root
/// (`~/.config/rv/microvm`, `MicroVMHelper.stateRoot`) and the caged
/// workspaces' homes (`~/.config/rv/workspaces`, `WorkspaceDeveloperHome`).
/// Chris, 22 Dec 2026 13:31Z ("Yes, keep only key files"): agents may list
/// and read box VM settings, step logs, disk headers and session logs; box
/// sign-in and seat files and other key files still stop. Split from
/// `SecretPathGuardRVLogs.swift`.
extension SecretPathGuard {
    /// Names directly in `microvm/` an agent may read (`MicroVMPins`'
    /// layout, `BoxProjectVMLayout`, `BoxStepsRecord`, `BoxCodeReview`).
    /// Any other name there stops: it may be a sign-in folder rv adds
    /// later. `claude-login` is Claude's shared login file
    /// (`BoxClaudeLogin.hostFolder`), so it is not here. `ready-stamp`
    /// holds an image name, the helper's path, size and time
    /// (`MicroVMReadyStamp.key`).
    private static let readableMicroVMNames: Set<String> = [
        "kernel", "initfs", "store", "rootfs", "guest", "steps", "downloads", "projects",
        ".lock", ".prepare-progress", "ready-stamp",
    ]

    /// Names in one box's folder (`microvm/projects/<id>/`) that hold a
    /// sign-in or a person's own files: the guest home disk (the agents'
    /// logins made in the box, `BoxProjectVMLayout.homeDisk`) and the
    /// staged home files (the person's own settings copied in,
    /// `BoxProjectVMLayout.homeStage`). `seats.json` and `homecoming/seats`
    /// stop on their word.
    private static let keyHoldingBoxNames: Set<String> = ["home.ext4", "home-stage"]

    /// Names in one caged workspace's folder (`workspaces/<id>/`) an agent
    /// may read: its tool caches, scratch and rv's shims. `home` is the
    /// caged agent's `$HOME`, where its tools keep their sign-ins.
    private static let readableWorkspaceNames: Set<String> = ["cache", "tmp", "bin"]

    /// For a lowercased path inside rv's config folder: nil when it is in
    /// neither box folder; else whether it holds a key, token or login, or
    /// is a folder that holds one (so a recursive read of it would reach
    /// one: `microvm`, `microvm/projects/<id>`, `workspaces/<id>`).
    static func boxFolderHoldsToken(_ parts: [String]) -> Bool? {
        guard let first = parts.first else { return nil }
        switch first {
        case "microvm":
            guard parts.count >= 2, readableMicroVMNames.contains(parts[1]) else { return true }
            guard parts[1] == "projects" else { return false }
            // `projects` and `projects/<id>` hold each box's home disk;
            // `homecoming` holds the seats' bundles.
            guard parts.count >= 4 else { return true }
            if keyHoldingBoxNames.contains(parts[3]) { return true }
            return parts[3] == "homecoming" && parts.count == 4
        case "workspaces":
            guard parts.count >= 3 else { return true }
            return readableWorkspaceNames.contains(parts[2]) == false
        default:
            return nil
        }
    }

    /// Whether an `xxd` with these operands only prints one file as hex:
    /// no `-r` (which writes binary), and no second name (its output file).
    static func xxdOnlyPrints(_ operands: [String]) -> Bool {
        let valued: Set<String> = ["-c", "-cols", "-g", "-groupsize", "-l", "-len", "-o", "-s", "-seek", "-n", "-name"]
        var names = 0
        var rest = operands[...]
        while let word = rest.first {
            rest = rest.dropFirst()
            if word.hasPrefix("-r") || word.hasPrefix("--r") { return false }
            if word.hasPrefix("-"), word.count > 1 {
                if valued.contains(word) { rest = rest.dropFirst() }
                continue
            }
            names += 1
        }
        return names <= 1
    }
}
