#if os(macOS)
import Darwin
import Foundation
import RVDomain

/// How `rv box close` came out on a folder hidden under a dead box's disk.
public enum WorkspacePutBackOutcome: Sendable, Equatable {
    /// The project's own files are at its path again.
    case putBack
    /// Something still stands inside the dead box's disk: left mounted.
    case inUse
    /// Nothing records where the project's files went: left mounted.
    case unclaimed
    case failed
}

/// How clearing a folder rv's own tests left came out.
public enum WorkspaceTestClearOutcome: Sendable, Equatable {
    /// The folder and its disk images are in rv's trash.
    case cleared
    /// The test still runs, or something is inside its disk.
    case inUse
    case failed
}

extension WorkspaceHosts {
    /// Whether any rv-style volume is mounted with no live host behind it.
    /// Reads the kernel's mount table only, so a list asks this before it
    /// pays for `hdiutil`.
    public static func mayHaveStrandedMounts() -> Bool {
        rvMountPoints().contains { point in
            switch inspect(project: point) {
            case .live, .starting, .recovering, .staleEndpoint: false
            case .absent, .orphaned, .blocked, .unsupported: true
            }
        }
    }

    /// The restore rvd's sweep runs for one hidden folder, now: detached
    /// only when nobody is inside, then the saved tree goes back.
    public static func putBack(project: String) -> WorkspacePutBackOutcome {
        guard let directory = WorkspaceHostLocation.configurationDirectory() else { return .failed }
        let folder = resolvedMountPath(project)
        let use = mountUse(folder)
        // rvd's sweep got there first.
        if use == .notMounted { return inspect(project: folder) == .absent ? .putBack : .failed }
        guard let mount = strandedMount(over: folder) else { return .failed }
        switch sweepDecision(mount.restoresOnStart ? .markedMount : .unclaimedMount, use: use) {
        case .restoreMarked:
            return restoreMarkedMount(folder, gateDirectory: directory) ? .putBack : .failed
        case .skipInUse: return .inUse
        case .leave: return .unclaimed
        case .recoverSession: return .failed
        }
    }

    /// Whether nothing is inside the volume over `project` (or none is).
    public static func isMountIdle(project: String) -> Bool {
        switch mountUse(resolvedMountPath(project)) {
        case .idle, .notMounted: true
        case .inUse, .unknown: false
        }
    }

    /// Moves a folder rv's own tests left, and the disk images its records
    /// name, into rv's trash. Never while its test runs, a box starts in
    /// it, or anything is inside its volume. `detach` is never forced.
    /// Every step repeats safely.
    public static func clearTestFolder(
        project: String, trash: BoxTrash, now: Date, detach: (String) -> Bool
    ) -> WorkspaceTestClearOutcome {
        guard let folder = BoxOwnTestFolder(project), let directory = WorkspaceHostLocation.configurationDirectory()
        else { return .failed }
        if let pid = folder.pid, kill(pid, 0) == 0 || errno == EPERM { return .inUse }
        switch inspect(project: project) {
        case .live, .starting, .recovering: return .inUse
        case .absent, .orphaned, .staleEndpoint, .blocked, .unsupported: break
        }
        // Held for the whole clear, so no box starts in the folder meanwhile.
        let gate = WorkspaceOwnerLock.gatePath(directory: directory, canonicalProject: resolvedMountPath(project))
        guard case .acquired(let lock) = WorkspaceOwnerLock.acquire(path: gate, create: true) else { return .inUse }
        defer { lock.release() }

        var images = testImages(folder, lifecycleLog: WorkspaceHostLocation.lifecycleLog(in: directory))
        let mounted = mountTable().filter { folder.holds($0.value) }
        if mounted.isEmpty == false {
            let disk = diskLeftovers()
            guard disk.attachedKnown else { return .failed }
            for (_, point) in mounted {
                // Only rv's own image with no live box: anything else stays.
                guard let image = disk.stranded.first(where: { $0.mountPoint.map(resolvedMountPath) == resolvedMountPath(point) }),
                    let device = image.device
                else { return .failed }
                guard isMountIdle(project: point) else { return .inUse }
                guard detach(device) else { return .inUse }
                images.insert(image.imagePath)
            }
            guard mountTable().contains(where: { folder.holds($0.value) }) == false else { return .failed }
        }
        guard case .success = trash.moveFolder(folder.root, now: now) else {
            // Another leftover in the same tree already took it along.
            return FileManager.default.fileExists(atPath: folder.root) ? .failed : .cleared
        }
        // The images hold nothing the person made; one still attached stays
        // for `rv box tidy`.
        if let attached = attachedImageNames() {
            for image in images.sorted() where attached.contains(PathText.lastComponent(image)) == false {
                _ = trash.move(image, now: now)
            }
        }
        return .cleared
    }

    /// The disk images records of boxes inside `folder` name.
    static func testImages(_ folder: BoxOwnTestFolder, lifecycleLog: URL) -> Set<String> {
        Set(WorkspaceLifecycleLog.records(at: lifecycleLog).compactMap { record in
            guard folder.holds(record.originalPath), let path = record.identity?.imagePath,
                AttachedWorkspaceImage.isWorkspaceImage(path)
            else { return nil }
            return path
        })
    }
}
#endif
