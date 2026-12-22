#if os(macOS)
import Darwin
import Foundation
import RVDomain

/// A project the sweep looks at: an rv volume left over a folder with no
/// live host behind it.
public struct WorkspaceSweepCandidate: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// The host died after journaling `.created`: the journal says where
        /// the project went, and recovery is what the next start would run.
        case orphanedSession
        /// The host died mid-start: an orphan marker names the image.
        case markedMount
        /// Nothing records where the project went. Never touched.
        case unclaimedMount
    }

    public var project: String
    public var kind: Kind

    public init(project: String, kind: Kind) {
        self.project = project
        self.kind = kind
    }
}

/// Whether anyone stands in the volume mounted at a project.
enum WorkspaceMountUse: Sendable, Equatable {
    case notMounted
    case idle
    case inUse([pid_t])
    /// The process list could not be read: treated as in use.
    case unknown
}

enum WorkspaceSweepDecision: Sendable, Equatable {
    case recoverSession
    case restoreMarked
    case skipInUse
    case leave
}

/// What one sweep did, by project.
public struct WorkspaceSweepReport: Sendable, Equatable {
    /// Put back: the project's own folder is there again.
    public var restored: [String] = []
    /// Someone still works inside the volume, so it was left mounted.
    public var inUse: [String] = []
    /// Nothing records where the project went, so it was left alone.
    public var unclaimed: [String] = []
    /// A restore that ran and did not finish; the next start or sweep retries.
    public var failed: [String] = []
    /// Why each of `failed` stayed, where rv knows.
    public var reasons: [String: String] = [:]

    public init() {}

    public var isEmpty: Bool {
        restored.isEmpty && inUse.isEmpty && unclaimed.isEmpty && failed.isEmpty
    }
}

extension WorkspaceHosts {
    /// Pure. A volume someone is in, or one whose users cannot be read, is
    /// never detached: recovery's detach falls back to force, and a shell
    /// standing in a detached volume has a folder that no longer exists.
    static func sweepDecision(_ kind: WorkspaceSweepCandidate.Kind, use: WorkspaceMountUse) -> WorkspaceSweepDecision {
        switch (kind, use) {
        case (.unclaimedMount, _):
            return .leave
        case (_, .inUse), (_, .unknown):
            return .skipInUse
        case (.orphanedSession, .notMounted), (.orphanedSession, .idle):
            return .recoverSession
        case (.markedMount, .idle):
            return .restoreMarked
        case (.markedMount, .notMounted):
            // Gone since the scan: whoever detached it owns the restore.
            return .leave
        }
    }

    static func sweep(
        _ candidates: [WorkspaceSweepCandidate],
        use: (String) -> WorkspaceMountUse,
        recoverSession: (String) -> Bool,
        restoreMarked: (String) -> Bool
    ) -> WorkspaceSweepReport {
        var report = WorkspaceSweepReport()
        for candidate in candidates {
            let project = candidate.project
            switch sweepDecision(candidate.kind, use: use(project)) {
            case .leave:
                if candidate.kind == .unclaimedMount { report.unclaimed.append(project) }
            case .skipInUse:
                report.inUse.append(project)
            case .recoverSession:
                if recoverSession(project) { report.restored.append(project) } else { report.failed.append(project) }
            case .restoreMarked:
                if restoreMarked(project) { report.restored.append(project) } else { report.failed.append(project) }
            }
        }
        return report
    }

    /// Put back every project a dead host left under an rv volume, when no
    /// one is inside it. rvd runs this at start and every minute.
    public static func sweepStranded() -> WorkspaceSweepReport {
        guard let directory = WorkspaceHostLocation.configurationDirectory() else { return WorkspaceSweepReport() }
        let lifecycleLog = WorkspaceHostLocation.lifecycleLog(in: directory)
        let runtimeLog = WorkspaceHostLocation.runtimeLog(in: directory)
        var reasons: [String: String] = [:]
        var report = sweep(
            strandedCandidates(configurationDirectory: directory),
            use: mountUse,
            recoverSession: { project in
                guard let workspace = WorkingDirectory(validating: project) else { return false }
                let outcome = WorkspaceRecovery.recover(workspace, lifecycleLog: lifecycleLog, runtimeLog: runtimeLog)
                if case .recovered = outcome { return true }
                if case .blocked(let block) = outcome { reasons[project] = "its recovery stopped at \(block.reason.rawValue)" }
                return false
            },
            restoreMarked: { project in
                restoreMarkedMount(project, gateDirectory: directory) { reasons[project] = $0 }
            }
        )
        report.reasons = reasons
        return report
    }

    static func strandedCandidates(configurationDirectory directory: URL) -> [WorkspaceSweepCandidate] {
        let inspect: (String) -> WorkspaceAttachment = {
            WorkspaceDiscovery.inspect(project: $0, configurationDirectory: directory)
        }
        let sessions = leftovers(
            lifecycleLog: WorkspaceHostLocation.lifecycleLog(in: directory),
            projectExists: { FileManager.default.fileExists(atPath: $0) },
            inspect: inspect
        ).compactMap { leftover -> WorkspaceSweepCandidate? in
            guard case .orphaned = leftover.attachment else { return nil }
            return WorkspaceSweepCandidate(project: leftover.project, kind: .orphanedSession)
        }
        // `hdiutil` only when an rv-style mount has no live host behind it.
        guard rvMountPoints().contains(where: { hostless(inspect($0)) }) else { return sessions }
        let mounts = diskLeftovers().strandedMounts.compactMap { image -> WorkspaceSweepCandidate? in
            guard let mountPoint = image.mountPoint else { return nil }
            let project = resolvedMountPath(mountPoint)
            let claimed = orphanMarkerClaims(imagePath: image.imagePath, workspacePath: project)
            return WorkspaceSweepCandidate(project: project, kind: claimed ? .markedMount : .unclaimedMount)
        }
        return sessions + mounts
    }

    private static func hostless(_ attachment: WorkspaceAttachment) -> Bool {
        switch attachment {
        case .live, .starting, .recovering, .staleEndpoint: false
        case .absent, .orphaned, .blocked, .unsupported: true
        }
    }

    /// Mount points of HFS volumes mounted `nobrowse`, as establish mounts
    /// rv's images. Read from the kernel table, so it costs no tool run.
    static func rvMountPoints() -> [String] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return [] }
        return (0..<Int(count)).compactMap { index in
            var entry = buffer[index]
            let type = withUnsafeBytes(of: &entry.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard type == "hfs", entry.f_flags & UInt32(MNT_DONTBROWSE) != 0 else { return nil }
            return withUnsafeBytes(of: &entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
    }

    static func mountUse(_ project: String) -> WorkspaceMountUse {
        guard let device = WorkspaceMountUsers.mountedDevice(project) else { return .notMounted }
        guard let users = WorkspaceMountUsers.processes(on: device) else { return .unknown }
        return users.isEmpty ? .idle : .inUse(users)
    }

    /// The marker restore a start runs, under the project's start gate so a
    /// host still mid-start (it holds the gate) is never undone.
    static func restoreMarkedMount(
        _ project: String, gateDirectory: URL, why: (String) -> Void = { _ in }
    ) -> Bool {
        let gate = WorkspaceOwnerLock.gatePath(directory: gateDirectory, canonicalProject: project)
        guard case .acquired(let lock) = WorkspaceOwnerLock.acquire(path: gate, create: true) else {
            why("a box is starting there, or its start lock can't be taken")
            return false
        }
        defer { lock.release() }
        return recoverOrphanedSavedTree(at: project, blocked: { why($0.rawValue) }) == .restored
    }
}
#endif
