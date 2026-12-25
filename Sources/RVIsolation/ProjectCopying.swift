#if os(Linux)
import CRVLinux
import Glibc
import RVIsolationCore

/// Copies a project into a folder of rv's own, and records what both hold
/// name by name. The project is only read.
///
/// Build folders, other checkouts, sockets and what can't be read stay out.
/// A file with a second name is copied like any other: the copy has its own,
/// and publishing never writes in place, so the other name is never written.
/// Attributes stay in the project, where publishing keeps them: no box
/// brings one home, and an SELinux label is the copy's own.
struct ProjectCopying {
    /// The room a copy leaves on its disk.
    static let spare: UInt64 = 512 << 20

    private(set) var baseline: [String: ProjectBaseline] = [:]
    private(set) var leftOut: [ProjectLeftOut] = []
    private let device: UInt64
    private var content: FileContentCopy

    /// `project` and `copy` are open folders; `copy` is empty.
    static func copy(
        project: Int32, to copy: Int32
    ) -> Result<(baseline: [String: ProjectBaseline], leftOut: [ProjectLeftOut]), ProjectTreeError> {
        guard let device = ProjectTree.info(project).map({ UInt64($0.st_dev) }) else {
            return .failure(.failed(".", errno))
        }
        var copying = ProjectCopying(device: device, content: FileContentCopy(spare: spare))
        do throws(ProjectTreeError) {
            try copying.copyFolder(project, to: copy, prefix: "", depth: 0)
        } catch {
            return .failure(error)
        }
        return .success((copying.baseline, copying.leftOut.sorted { $0.relative < $1.relative }))
    }

    private init(device: UInt64, content: FileContentCopy) {
        self.device = device
        self.content = content
    }

    private mutating func copyFolder(
        _ from: Int32, to: Int32, prefix: String, depth: Int
    ) throws(ProjectTreeError) {
        guard depth < ProjectTree.deepest else { throw .tooDeep(prefix) }
        let listing: ProjectTree.Listing
        switch ProjectTree.list(from, device: device, isRoot: prefix.isEmpty) {
        case .success(let read): listing = read
        case .failure(.failed(_, let reason)): throw .failed(prefix, reason)
        case .failure(let error): throw error
        }
        leftOut += listing.leftOut.map { ProjectLeftOut(relative: prefix + $0.name, reason: $0.reason) }
        for entry in listing.entries {
            if blockingWorkIsCancelled() { throw .cancelled }
            let relative = prefix + entry.name
            switch entry.stamp.kind {
            case .file: try copyFile(entry.name, from: from, to: to, relative: relative)
            case .link: try copyLink(entry, from: from, to: to, relative: relative)
            case .folder: try copyChild(entry, from: from, to: to, relative: relative, depth: depth)
            }
        }
    }

    private mutating func copyChild(
        _ entry: ProjectTree.Entry, from: Int32, to: Int32, relative: String, depth: Int
    ) throws(ProjectTreeError) {
        guard let source = ProjectTree.openFolder(entry.name, in: from) else {
            try skip(relative)
            return
        }
        // Owner-only until everything is in it, whatever its mode says.
        guard mkdirat(to, entry.name, 0o700) == 0, let made = ProjectTree.openFolder(entry.name, in: to) else {
            throw failure(relative)
        }
        try copyFolder(source.raw, to: made.raw, prefix: relative + "/", depth: depth + 1)
        guard fchmod(made.raw, entry.stamp.mode) == 0 else { throw failure(relative) }
        try record(relative, project: entry.stamp, copy: made.raw)
    }

    private mutating func copyLink(
        _ entry: ProjectTree.Entry, from: Int32, to: Int32, relative: String
    ) throws(ProjectTreeError) {
        guard let target = ProjectTree.linkTarget(entry.name, in: from) else {
            try skip(relative)
            return
        }
        guard symlinkat(target, to, entry.name) == 0,
            let copied = ProjectTree.info(entry.name, in: to).flatMap(ProjectFileStamp.init)
        else { throw failure(relative) }
        baseline[relative] = ProjectBaseline(project: entry.stamp, copy: copied)
    }

    private mutating func copyFile(
        _ name: String, from: Int32, to: Int32, relative: String
    ) throws(ProjectTreeError) {
        guard let source = ProjectTree.openFile(name, in: from) else {
            try skip(relative)
            return
        }
        // Read from the open file, before its bytes: someone who writes in it
        // meanwhile has changed it since.
        guard let info = ProjectTree.info(source.raw), let stamp = ProjectFileStamp(info), stamp.kind == .file else {
            leftOut.append(ProjectLeftOut(relative: relative, reason: .special))
            return
        }
        guard let copy = OwnedDescriptor(
            openat(to, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        else { throw failure(relative) }
        try content.copy(from: source.raw, to: copy.raw, size: info.st_size, name: relative)
        // When it was written tells build tools what is stale.
        let times = [info.st_atim, info.st_mtim]
        guard fchmod(copy.raw, stamp.mode) == 0, futimens(copy.raw, times) == 0 else { throw failure(relative) }
        try record(relative, project: stamp, copy: copy.raw)
        if GitIndex.isIndex(relative) { baseline[relative]?.staged = GitIndex.digest(of: source.raw) }
    }

    private mutating func record(
        _ relative: String, project: ProjectFileStamp, copy: Int32
    ) throws(ProjectTreeError) {
        guard let copied = ProjectTree.info(copy).flatMap(ProjectFileStamp.init) else { throw failure(relative) }
        baseline[relative] = ProjectBaseline(project: project, copy: copied)
    }

    /// What could not be opened: not yours to read, or gone since it was
    /// listed. Anything else ends the copy.
    private mutating func skip(_ relative: String) throws(ProjectTreeError) {
        switch errno {
        case ENOENT, ENOTDIR, ELOOP, EINVAL: return
        case EACCES, EPERM: leftOut.append(ProjectLeftOut(relative: relative, reason: .unreadable))
        default: throw failure(relative)
        }
    }

    private func failure(_ relative: String) -> ProjectTreeError { .ofCall(relative) }
}

extension ProjectTreeError {
    /// The call that just failed, by its error number.
    static func ofCall(_ relative: String) -> ProjectTreeError {
        errno == ENOSPC || errno == EDQUOT ? .diskFull : .failed(relative, errno)
    }
}

/// Copies file contents the cheapest way both files allow: shared blocks
/// (btrfs, XFS), a copy inside the kernel, or bytes through this process.
/// Gaps in a file stay gaps.
struct FileContentCopy {
    /// How much is copied between two looks at the clock and the disk.
    private static let stride = 32 << 20

    /// The room left on the disk that is written to.
    let spare: UInt64
    /// Tries shared blocks, until the file system says it has none.
    private var clones = true
    private var sinceLook = Self.stride

    init(spare: UInt64, clones: Bool = true) {
        self.spare = spare
        self.clones = clones
    }

    /// `to` is empty. A file that grows while it is read is copied up to
    /// `size`.
    mutating func copy(from: Int32, to: Int32, size: off_t, name: String) throws(ProjectTreeError) {
        guard size > 0 else { return }
        if clones {
            if rv_linux_clone_file(from, to) == 0 { return }
            // EINVAL is about this one file.
            if errno != EINVAL { clones = false }
        }
        var at: off_t = 0
        while at < size {
            let start = rv_linux_next_data(from, at)
            if start < 0, errno == ENXIO { break }
            // A file system that knows no gaps has one run of bytes.
            let gap = start < 0 ? size : rv_linux_next_gap(from, start)
            let end = gap < 0 ? size : min(gap, size)
            at = max(at, start)
            guard try copyRun(from: from, to: to, at: at, end: end, name: name) else { break }
            at = max(end, at + 1)
        }
        // The gap at the end, unless the file got shorter meanwhile.
        let left = ProjectTree.info(from).map { min(size, $0.st_size) } ?? size
        guard ftruncate(to, left) == 0 else { throw .ofCall(name) }
    }

    /// False when the file ended before `end`.
    private mutating func copyRun(
        from: Int32, to: Int32, at start: off_t, end: off_t, name: String
    ) throws(ProjectTreeError) -> Bool {
        var at = start
        while at < end {
            try look(to)
            let want = min(end - at, Self.stride)
            var copied = rv_linux_copy_range(from, to, at, want)
            if copied < 0, [EXDEV, EINVAL, ENOSYS, ENOTSUP, EPERM].contains(errno) {
                copied = copyBytes(from: from, to: to, at: at, count: min(want, 1 << 20))
            }
            if copied < 0, errno == EINTR { continue }
            guard copied >= 0 else { throw .ofCall(name) }
            if copied == 0 { return false }
            at += copied
            sinceLook += copied
        }
        return true
    }

    private func copyBytes(from: Int32, to: Int32, at offset: off_t, count: Int) -> Int {
        var buffer = [UInt8](repeating: 0, count: count)
        let got = pread(from, &buffer, count, offset)
        guard got > 0 else { return got }
        // What a short write leaves is copied in the next turn.
        return pwrite(to, buffer, got, offset)
    }

    private mutating func look(_ to: Int32) throws(ProjectTreeError) {
        guard sinceLook >= Self.stride else { return }
        sinceLook = 0
        if blockingWorkIsCancelled() { throw .cancelled }
        var room = statvfs()
        guard fstatvfs(to, &room) == 0 else { return }
        if UInt64(room.f_bavail) * UInt64(room.f_frsize) < spare { throw .diskFull }
    }
}
#endif
